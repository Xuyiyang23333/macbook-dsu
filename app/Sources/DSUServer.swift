import Darwin
import Foundation

final class DSUServer {
    struct StatusSnapshot {
        let running: Bool
        let clientCount: Int
        let imuHz: Double
        let accel: Vec3
        let gyro: Vec3
        let bias: Vec3
    }

    private struct Subscriber {
        var expires: UInt64
        var packetNum: UInt32
        var lastTsUs: UInt64
    }

    private static let subscriptionTimeoutNs: UInt64 = 5_000_000_000

    let config: AppConfig
    let imu: SPUIMUReader
    private let accelMapper: AxisMapper
    private let gyroMapper: AxisMapper

    private let serverID: UInt32 = UInt32.random(in: 0...UInt32.max)
    private let queue = DispatchQueue(label: "macbook-dsu.server", qos: .userInteractive)
    private let stateLock = NSLock()

    private var sockFd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var timerSource: DispatchSourceTimer?
    private var subscribers: [Data: (addr: sockaddr_in, state: Subscriber)] = [:]

    private var isRunning = false
    private var lastHzCheckNs: UInt64 = 0
    private var lastIMUTotal: UInt64 = 0
    private var measuredIMUHz: Double = 0.0

    init(config: AppConfig, imu: SPUIMUReader) throws {
        self.config = config
        self.imu = imu
        self.accelMapper = try AxisMapper(spec: config.accelAxes)
        self.gyroMapper = try AxisMapper(spec: config.gyroAxes)
    }

    func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw SPUIMUError.message("创建 UDP Socket 失败: \(String(cString: strerror(errno)))")
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(config.port).bigEndian
        guard config.host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            Darwin.close(fd)
            throw SPUIMUError.message("无效的监听地址: \(config.host)")
        }

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let errStr = String(cString: strerror(errno))
            Darwin.close(fd)
            throw SPUIMUError.message("绑定 \(config.host):\(config.port) 失败: \(errStr)")
        }

        sockFd = fd
        lastHzCheckNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        let rSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        rSource.setEventHandler { [weak self] in
            self?.drainSocket()
        }
        rSource.setCancelHandler { [fd] in
            Darwin.close(fd)
        }
        readSource = rSource

        let intervalNs = max(1_000_000, 1_000_000_000 / max(20, config.rateHz))
        let tSource = DispatchSource.makeTimerSource(queue: queue)
        tSource.schedule(
            deadline: .now(),
            repeating: .nanoseconds(intervalNs),
            leeway: .microseconds(250)
        )
        tSource.setEventHandler { [weak self] in
            self?.tickStream()
        }
        timerSource = tSource

        stateLock.lock()
        isRunning = true
        stateLock.unlock()

        rSource.resume()
        tSource.resume()
    }

    func stop() {
        stateLock.lock()
        let wasRunning = isRunning
        isRunning = false
        stateLock.unlock()
        guard wasRunning else { return }

        queue.sync {
            timerSource?.cancel()
            timerSource = nil
            readSource?.cancel()
            readSource = nil
            subscribers.removeAll()
            sockFd = -1
        }
    }

    func statusSnapshot() -> StatusSnapshot {
        let snap = imu.snapshot()
        let mappedAccel = accelMapper.map(snap.accel)
        let scaledGyro = Vec3(
            x: gyroMapper.map(snap.gyro).x * config.gyroScale,
            y: gyroMapper.map(snap.gyro).y * config.gyroScale,
            z: gyroMapper.map(snap.gyro).z * config.gyroScale
        )
        let finalGyro = applyGyroDeadzone(scaledGyro, deadzoneDeg: config.gyroDeadzone)

        stateLock.lock()
        let running = isRunning
        let clientCount = subscribers.count
        let hz = measuredIMUHz
        stateLock.unlock()

        return StatusSnapshot(
            running: running,
            clientCount: clientCount,
            imuHz: hz,
            accel: mappedAccel,
            gyro: finalGyro,
            bias: snap.bias
        )
    }

    private func sendPacket(_ packet: [UInt8], to peer: sockaddr_in) {
        guard sockFd >= 0 else { return }
        var addr = peer
        packet.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = Darwin.sendto(sockFd, base, packet.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func drainSocket() {
        guard sockFd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 2048)
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        while true {
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.recvfrom(sockFd, base, 2048, 0, sa, &peerLen)
                    }
                }
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            handlePacket(Array(buffer[0..<n]), from: peer, nowNs: nowNs)
        }
    }

    private func matchesActiveSlot(flags: UInt8, reqSlot: UInt8, reqMac: ArraySlice<UInt8>) -> Bool {
        if flags == 0 { return true }
        if (flags & 0x01) != 0 && Int(reqSlot) == config.slot { return true }
        if (flags & 0x02) != 0 && reqMac.elementsEqual(DSUProtocol.macBytes) { return true }
        return false
    }

    private func handlePacket(_ data: [UInt8], from peer: sockaddr_in, nowNs: UInt64) {
        guard let parsed = DSUProtocol.validateDSUCPacket(data) else { return }
        let payload = parsed.payload
        let start = payload.startIndex

        switch parsed.eventType {
        case DSUProtocol.msgTypeVersion:
            sendPacket(DSUProtocol.buildVersionPacket(serverID: serverID), to: peer)

        case DSUProtocol.msgTypePorts:
            guard payload.count >= 4 else { return }
            let rawNum = Int32(bitPattern:
                UInt32(payload[start])
                | (UInt32(payload[start + 1]) << 8)
                | (UInt32(payload[start + 2]) << 16)
                | (UInt32(payload[start + 3]) << 24)
            )
            let count = max(0, min(4, Int(rawNum), payload.count - 4))
            for i in 0..<count {
                let reqSlot = payload[start + 4 + i]
                if reqSlot <= 3 {
                    sendPacket(
                        DSUProtocol.buildPortInfoPacket(
                            serverID: serverID,
                            slot: reqSlot,
                            activeSlot: UInt8(config.slot)
                        ),
                        to: peer
                    )
                }
            }

        case DSUProtocol.msgTypeData:
            guard payload.count >= 8 else { return }
            let flags = payload[start]
            let reqSlot = payload[start + 1]
            let reqMac = payload[(start + 2)..<(start + 8)]
            guard matchesActiveSlot(flags: flags, reqSlot: reqSlot, reqMac: reqMac) else { return }

            let key = Data([
                UInt8((peer.sin_addr.s_addr) & 0xFF),
                UInt8((peer.sin_addr.s_addr >> 8) & 0xFF),
                UInt8((peer.sin_addr.s_addr >> 16) & 0xFF),
                UInt8((peer.sin_addr.s_addr >> 24) & 0xFF),
                UInt8(peer.sin_port & 0xFF),
                UInt8((peer.sin_port >> 8) & 0xFF),
            ])
            var entry = subscribers[key] ?? (peer, Subscriber(expires: 0, packetNum: 0, lastTsUs: 0))
            entry.addr = peer
            entry.state.expires = nowNs + Self.subscriptionTimeoutNs

            let snap = imu.snapshot()
            if snap.accelCount > 0 && snap.gyroCount > 0 {
                sendData(to: peer, state: &entry.state, snap: snap)
            }
            subscribers[key] = entry

        default:
            break
        }
    }

    private func sendData(to peer: sockaddr_in, state: inout Subscriber, snap: SPUIMUReader.Snapshot) {
        let mappedAccel = accelMapper.map(snap.accel)
        let rawMappedGyro = gyroMapper.map(snap.gyro)
        let scaledGyro = Vec3(
            x: rawMappedGyro.x * config.gyroScale,
            y: rawMappedGyro.y * config.gyroScale,
            z: rawMappedGyro.z * config.gyroScale
        )
        let finalGyro = applyGyroDeadzone(scaledGyro, deadzoneDeg: config.gyroDeadzone)

        let tsUs = max(DSUProtocol.monotonicMicros(), state.lastTsUs &+ 1)
        state.lastTsUs = tsUs
        let pkt = DSUProtocol.buildDataPacket(
            serverID: serverID,
            slot: UInt8(config.slot),
            packetNum: state.packetNum,
            motionTsUs: tsUs,
            accel: mappedAccel,
            gyro: finalGyro
        )
        state.packetNum &+= 1
        sendPacket(pkt, to: peer)
    }

    private func tickStream() {
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let snap = imu.snapshot()

        if nowNs > lastHzCheckNs + 250_000_000 {
            let dt = Double(nowNs - lastHzCheckNs) / 1e9
            let total = snap.accelCount &+ snap.gyroCount
            let hz = Double(total &- lastIMUTotal) / (2.0 * dt)
            lastIMUTotal = total
            lastHzCheckNs = nowNs
            stateLock.lock()
            measuredIMUHz = hz
            stateLock.unlock()
        }

        subscribers = subscribers.filter { $0.value.state.expires > nowNs }
        guard !subscribers.isEmpty, snap.accelCount > 0, snap.gyroCount > 0 else { return }

        for key in Array(subscribers.keys) {
            guard var entry = subscribers[key] else { continue }
            sendData(to: entry.addr, state: &entry.state, snap: snap)
            subscribers[key] = entry
        }
    }
}
