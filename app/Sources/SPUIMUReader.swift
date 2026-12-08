import Foundation
import IOKit
import IOKit.hid

enum SPUIMUError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let msg): return msg
        }
    }
}

final class SPUIMUReader {
    struct Snapshot {
        let accel: Vec3
        let gyro: Vec3
        let accelCount: UInt64
        let gyroCount: UInt64
        let bias: Vec3
    }

    private final class CallbackBox {
        weak var reader: SPUIMUReader?
        let usage: Int32
        init(reader: SPUIMUReader, usage: Int32) {
            self.reader = reader
            self.usage = usage
        }
    }

    let rateHz: Int
    let reportIntervalUs: Int
    let accelAlpha: Double

    private let lock = NSLock()
    private var accel: Vec3 = .zero
    private var gyroRaw: Vec3 = .zero
    private var gyroBias: Vec3 = .zero
    private var accelCount: UInt64 = 0
    private var gyroCount: UInt64 = 0

    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var stopRequested = false
    private let readySem = DispatchSemaphore(value: 0)
    private var startError: Error?

    init(rateHz: Int = 200, accelAlpha: Double = 0.25) {
        self.rateHz = max(20, min(800, rateHz))
        self.reportIntervalUs = max(1250, min(50_000, 1_000_000 / self.rateHz))
        self.accelAlpha = max(0.01, min(1.0, accelAlpha))
    }

    func start() throws {
        lock.lock()
        stopRequested = false
        startError = nil
        accelCount = 0
        gyroCount = 0
        lock.unlock()

        let t = Thread { [weak self] in
            self?.runLoopMain()
        }
        t.name = "SPUIMUReader"
        t.qualityOfService = .userInteractive
        self.thread = t
        t.start()

        if readySem.wait(timeout: .now() + 5.0) == .timedOut {
            throw SPUIMUError.message("等待 SPU 传感器初始化超时")
        }
        if let err = startError {
            throw err
        }
    }

    func stop() {
        lock.lock()
        stopRequested = true
        let rl = runLoop
        lock.unlock()
        if let rl {
            CFRunLoopStop(rl)
        }
        let deadline = Date().addingTimeInterval(2.0)
        while let t = thread, !t.isFinished, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        thread = nil
    }

    @discardableResult
    func calibrate(duration: TimeInterval = 0.5) -> Vec3 {
        var samples: [Vec3] = []
        var lastCount: UInt64 = 0
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            lock.lock()
            let cnt = gyroCount
            let g = gyroRaw
            lock.unlock()
            if cnt != lastCount && cnt > 0 {
                samples.append(g)
                lastCount = cnt
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        if !samples.isEmpty {
            let n = Double(samples.count)
            let bx = samples.reduce(0.0) { $0 + $1.x } / n
            let by = samples.reduce(0.0) { $0 + $1.y } / n
            let bz = samples.reduce(0.0) { $0 + $1.z } / n
            lock.lock()
            gyroBias = Vec3(x: bx, y: by, z: bz)
            lock.unlock()
        }
        lock.lock()
        let bias = gyroBias
        lock.unlock()
        return bias
    }

    func snapshot() -> Snapshot {
        lock.lock()
        let snap = Snapshot(
            accel: accel,
            gyro: Vec3(
                x: gyroRaw.x - gyroBias.x,
                y: gyroRaw.y - gyroBias.y,
                z: gyroRaw.z - gyroBias.z
            ),
            accelCount: accelCount,
            gyroCount: gyroCount,
            bias: gyroBias
        )
        lock.unlock()
        return snap
    }

    private func handleReport(usage: Int32, report: UnsafePointer<UInt8>, length: CFIndex) {
        guard length == 22 else { return }
        func readInt32LE(_ offset: Int) -> Int32 {
            let u = UInt32(report[offset])
                | (UInt32(report[offset + 1]) << 8)
                | (UInt32(report[offset + 2]) << 16)
                | (UInt32(report[offset + 3]) << 24)
            return Int32(bitPattern: u)
        }
        let vec = Vec3(
            x: Double(readInt32LE(6)) / 65536.0,
            y: Double(readInt32LE(10)) / 65536.0,
            z: Double(readInt32LE(14)) / 65536.0
        )

        lock.lock()
        if usage == 3 {
            if accelCount > 0 && accelAlpha < 1.0 {
                let a = accelAlpha
                accel = Vec3(
                    x: accel.x + a * (vec.x - accel.x),
                    y: accel.y + a * (vec.y - accel.y),
                    z: accel.z + a * (vec.z - accel.z)
                )
            } else {
                accel = vec
            }
            accelCount &+= 1
        } else if usage == 9 {
            gyroRaw = vec
            gyroCount &+= 1
        }
        lock.unlock()
    }

    private static func getIntProperty(_ entry: io_registry_entry_t, key: String) -> Int? {
        guard let cfVal = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        else { return nil }
        return (cfVal as? NSNumber)?.intValue
    }

    private func wakeSPUDrivers() throws {
        guard let matching = IOServiceMatching("AppleSPUHIDDriver") else { return }
        var iter: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(mach_port_t(0), matching, &iter)
        guard kr == KERN_SUCCESS, iter != 0 else { return }
        defer { IOObjectRelease(iter) }

        while true {
            let drv = IOIteratorNext(iter)
            if drv == 0 { break }
            defer { IOObjectRelease(drv) }

            var up = Self.getIntProperty(drv, key: "PrimaryUsagePage")
            var u = Self.getIntProperty(drv, key: "PrimaryUsage")
            if up == nil || u == nil {
                var parent: io_registry_entry_t = 0
                if IORegistryEntryGetParentEntry(drv, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 {
                    if up == nil { up = Self.getIntProperty(parent, key: "PrimaryUsagePage") }
                    if u == nil { u = Self.getIntProperty(parent, key: "PrimaryUsage") }
                    IOObjectRelease(parent)
                }
            }

            if up == 0xFF00, let u, (u == 3 || u == 9) {
                let props: [(String, Int)] = [
                    ("SensorPropertyReportingState", 1),
                    ("SensorPropertyPowerState", 1),
                    ("ReportInterval", reportIntervalUs),
                ]
                for (name, value) in props {
                    let ret = IORegistryEntrySetCFProperty(drv, name as CFString, NSNumber(value: value))
                    let retU = UInt32(bitPattern: ret)
                    if retU == 0xE000_02C1 || retU == 0xE000_02CD || retU == 0xE000_02E2 {
                        throw SPUIMUError.message(
                            String(format: "无权限设置 %@ (IOReturn=0x%08x)，请确认 App 未启用沙盒", name, retU)
                        )
                    }
                }
            }
        }
    }

    private func findIMUServices() throws -> [(service: io_service_t, usage: Int32)] {
        guard let matching = IOServiceMatching("AppleSPUHIDDevice") else {
            throw SPUIMUError.message("无法创建 AppleSPUHIDDevice 匹配字典")
        }
        var iter: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(mach_port_t(0), matching, &iter)
        guard kr == KERN_SUCCESS, iter != 0 else {
            throw SPUIMUError.message(String(format: "枚举 AppleSPUHIDDevice 失败 (0x%08x)", UInt32(bitPattern: kr)))
        }
        defer { IOObjectRelease(iter) }

        var found: [(io_service_t, Int32)] = []
        while true {
            let svc = IOIteratorNext(iter)
            if svc == 0 { break }
            let up = Self.getIntProperty(svc, key: "PrimaryUsagePage")
            let u = Self.getIntProperty(svc, key: "PrimaryUsage")
            if up == 0xFF00, let u, (u == 3 || u == 9) {
                found.append((svc, Int32(u)))
            } else {
                IOObjectRelease(svc)
            }
        }
        return found
    }

    private func runLoopMain() {
        var services: [(io_service_t, Int32)] = []
        var openedDevices: [IOHIDDevice] = []
        var boxes: [Unmanaged<CallbackBox>] = []
        var buffers: [UnsafeMutablePointer<UInt8>] = []
        var currentRL: CFRunLoop?

        defer {
            for dev in openedDevices {
                if let rl = currentRL {
                    IOHIDDeviceUnscheduleFromRunLoop(dev, rl, CFRunLoopMode.defaultMode.rawValue)
                }
                IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            for box in boxes { box.release() }
            for buf in buffers { buf.deallocate() }
            for (svc, _) in services { IOObjectRelease(svc) }
        }

        do {
            try wakeSPUDrivers()
            services = try findIMUServices()
            let usages = Set(services.map { $0.1 })
            guard usages.contains(3) && usages.contains(9) else {
                throw SPUIMUError.message("未检测到 MacBook 内置 6 轴 IMU（仅找到 usage: \(Array(usages))）")
            }

            guard let rl = CFRunLoopGetCurrent() else {
                throw SPUIMUError.message("无法获取当前线程 CFRunLoop")
            }
            currentRL = rl
            lock.lock()
            runLoop = rl
            lock.unlock()

            let callback: IOHIDReportCallback = { context, _, _, _, _, report, reportLength in
                guard let context else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
                box.reader?.handleReport(usage: box.usage, report: report, length: reportLength)
            }

            for (svc, usage) in services {
                guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc) else {
                    throw SPUIMUError.message("IOHIDDeviceCreate 失败 (usage \(usage))")
                }
                let kr = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
                if kr != kIOReturnSuccess {
                    throw SPUIMUError.message(
                        String(format: "IOHIDDeviceOpen 失败 usage %d (0x%08x)", usage, UInt32(bitPattern: kr))
                    )
                }

                let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
                let box = Unmanaged.passRetained(CallbackBox(reader: self, usage: usage))
                buffers.append(buf)
                boxes.append(box)
                openedDevices.append(dev)

                IOHIDDeviceRegisterInputReportCallback(dev, buf, 4096, callback, box.toOpaque())
                IOHIDDeviceScheduleWithRunLoop(dev, rl, CFRunLoopMode.defaultMode.rawValue)
            }

            readySem.signal()

            while true {
                lock.lock()
                let shouldStop = stopRequested
                lock.unlock()
                if shouldStop { break }
                CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.1, false)
            }
        } catch {
            startError = error
            readySem.signal()
        }
    }
}
