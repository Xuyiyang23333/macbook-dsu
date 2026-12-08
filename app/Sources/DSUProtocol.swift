import Darwin
import Foundation

struct Vec3: Equatable {
    var x: Double
    var y: Double
    var z: Double

    static let zero = Vec3(x: 0, y: 0, z: 0)
}

enum AxisMapperError: LocalizedError {
    case invalidSpec(String)

    var errorDescription: String? {
        switch self {
        case .invalidSpec(let spec):
            return "无效的轴向映射 \"\(spec)\"（需要 3 个由逗号分隔的轴，例如 x,z,-y）"
        }
    }
}

struct AxisMapper {
    let spec: String
    private let map0: (idx: Int, sign: Double)
    private let map1: (idx: Int, sign: Double)
    private let map2: (idx: Int, sign: Double)

    init(spec: String) throws {
        let parts = spec.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard parts.count == 3 else {
            throw AxisMapperError.invalidSpec(spec)
        }
        var parsed: [(Int, Double)] = []
        for raw in parts {
            guard !raw.isEmpty else { throw AxisMapperError.invalidSpec(spec) }
            var sign = 1.0
            var axis = raw[...]
            if axis.first == "+" {
                axis = axis.dropFirst()
            } else if axis.first == "-" {
                sign = -1.0
                axis = axis.dropFirst()
            }
            let idx: Int
            switch axis {
            case "x": idx = 0
            case "y": idx = 1
            case "z": idx = 2
            default: throw AxisMapperError.invalidSpec(spec)
            }
            parsed.append((idx, sign))
        }
        self.spec = spec
        self.map0 = parsed[0]
        self.map1 = parsed[1]
        self.map2 = parsed[2]
    }

    func map(_ v: Vec3) -> Vec3 {
        let arr = (v.x, v.y, v.z)
        func pick(_ idx: Int) -> Double {
            switch idx {
            case 0: return arr.0
            case 1: return arr.1
            default: return arr.2
            }
        }
        return Vec3(
            x: pick(map0.idx) * map0.sign,
            y: pick(map1.idx) * map1.sign,
            z: pick(map2.idx) * map2.sign
        )
    }
}

func applyGyroDeadzone(_ gyro: Vec3, deadzoneDeg: Double) -> Vec3 {
    guard deadzoneDeg > 0 else { return gyro }
    let rate = sqrt(gyro.x * gyro.x + gyro.y * gyro.y + gyro.z * gyro.z)
    guard rate > deadzoneDeg else { return .zero }
    let keep = (rate - deadzoneDeg) / rate
    return Vec3(x: gyro.x * keep, y: gyro.y * keep, z: gyro.z * keep)
}

enum DSUProtocol {
    static let magicServer: [UInt8] = [0x44, 0x53, 0x55, 0x53]  // "DSUS"
    static let magicClient: [UInt8] = [0x44, 0x53, 0x55, 0x43]  // "DSUC"
    static let version: UInt16 = 1001

    static let msgTypeVersion: UInt32 = 0x100000
    static let msgTypePorts: UInt32 = 0x100001
    static let msgTypeData: UInt32 = 0x100002

    static let macBytes: [UInt8] = [0x02, 0x00, 0x00, 0x4D, 0x41, 0x43]

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32(_ data: [UInt8], count: Int? = nil) -> UInt32 {
        let n = count ?? data.count
        var crc: UInt32 = 0xFFFF_FFFF
        for i in 0..<n {
            crc = crcTable[Int((crc ^ UInt32(data[i])) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func monotonicMicros() -> UInt64 {
        return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000
    }

    private static func appendU16LE(_ v: UInt16, to buf: inout [UInt8]) {
        buf.append(UInt8(v & 0xFF))
        buf.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendU32LE(_ v: UInt32, to buf: inout [UInt8]) {
        buf.append(UInt8(v & 0xFF))
        buf.append(UInt8((v >> 8) & 0xFF))
        buf.append(UInt8((v >> 16) & 0xFF))
        buf.append(UInt8((v >> 24) & 0xFF))
    }

    private static func appendU64LE(_ v: UInt64, to buf: inout [UInt8]) {
        for shift in stride(from: 0, to: 64, by: 8) {
            buf.append(UInt8((v >> shift) & 0xFF))
        }
    }

    private static func appendFloatLE(_ v: Float, to buf: inout [UInt8]) {
        appendU32LE(v.bitPattern, to: &buf)
    }

    private static func readU16LE(_ data: [UInt8], at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readU32LE(_ data: [UInt8], at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    static func buildPacket(serverID: UInt32, eventType: UInt32, payload: [UInt8]) -> [UInt8] {
        var pkt: [UInt8] = []
        pkt.reserveCapacity(20 + payload.count)
        pkt.append(contentsOf: magicServer)
        appendU16LE(version, to: &pkt)
        appendU16LE(UInt16(4 + payload.count), to: &pkt)
        appendU32LE(0, to: &pkt)  // CRC32 placeholder at 8...11
        appendU32LE(serverID, to: &pkt)
        appendU32LE(eventType, to: &pkt)
        pkt.append(contentsOf: payload)

        let crc = crc32(pkt)
        pkt[8] = UInt8(crc & 0xFF)
        pkt[9] = UInt8((crc >> 8) & 0xFF)
        pkt[10] = UInt8((crc >> 16) & 0xFF)
        pkt[11] = UInt8((crc >> 24) & 0xFF)
        return pkt
    }

    static func appendSharedSlotInfo(slot: UInt8, activeSlot: UInt8, to buf: inout [UInt8]) {
        if slot == activeSlot {
            buf.append(slot)
            buf.append(2)  // state: Connected
            buf.append(2)  // model: Full Gyro
            buf.append(1)  // connection: USB
            buf.append(contentsOf: macBytes)
            buf.append(0x05)  // battery: Full
        } else {
            buf.append(slot)
            buf.append(contentsOf: repeatElement(0 as UInt8, count: 10))
        }
    }

    static func buildVersionPacket(serverID: UInt32) -> [UInt8] {
        var payload: [UInt8] = []
        appendU16LE(version, to: &payload)
        return buildPacket(serverID: serverID, eventType: msgTypeVersion, payload: payload)
    }

    static func buildPortInfoPacket(serverID: UInt32, slot: UInt8, activeSlot: UInt8) -> [UInt8] {
        var payload: [UInt8] = []
        payload.reserveCapacity(12)
        appendSharedSlotInfo(slot: slot, activeSlot: activeSlot, to: &payload)
        payload.append(0)
        return buildPacket(serverID: serverID, eventType: msgTypePorts, payload: payload)
    }

    static func buildDataPacket(
        serverID: UInt32,
        slot: UInt8,
        packetNum: UInt32,
        motionTsUs: UInt64,
        accel: Vec3,
        gyro: Vec3
    ) -> [UInt8] {
        var payload: [UInt8] = []
        payload.reserveCapacity(80)
        appendSharedSlotInfo(slot: slot, activeSlot: slot, to: &payload)  // 11 bytes (offsets 20..30)
        payload.append(1)  // connected = 1 (31)
        appendU32LE(packetNum, to: &payload)  // 32..35
        payload.append(contentsOf: [0, 0, 0, 0])  // buttons1, buttons2, home, touch_btn (36..39)
        payload.append(contentsOf: [128, 128, 128, 128])  // neutral sticks (40..43)
        payload.append(contentsOf: repeatElement(0 as UInt8, count: 12))  // analog buttons (44..55)
        payload.append(contentsOf: repeatElement(0 as UInt8, count: 12))  // touch1 + touch2 (56..67)
        appendU64LE(motionTsUs, to: &payload)  // 68..75
        appendFloatLE(Float(accel.x), to: &payload)  // 76..79
        appendFloatLE(Float(accel.y), to: &payload)  // 80..83
        appendFloatLE(Float(accel.z), to: &payload)  // 84..87
        appendFloatLE(Float(gyro.x), to: &payload)  // 88..91
        appendFloatLE(Float(gyro.y), to: &payload)  // 92..95
        appendFloatLE(Float(gyro.z), to: &payload)  // 96..99
        return buildPacket(serverID: serverID, eventType: msgTypeData, payload: payload)
    }

    static func validateDSUCPacket(
        _ data: [UInt8]
    ) -> (clientID: UInt32, eventType: UInt32, payload: ArraySlice<UInt8>)? {
        guard data.count >= 20 else { return nil }
        guard data[0] == magicClient[0],
              data[1] == magicClient[1],
              data[2] == magicClient[2],
              data[3] == magicClient[3]
        else { return nil }

        let ver = readU16LE(data, at: 4)
        let length = Int(readU16LE(data, at: 6))
        guard ver == version, length >= 4, data.count >= 16 + length else { return nil }

        let recvCRC = readU32LE(data, at: 8)
        let clientID = readU32LE(data, at: 12)
        var check = Array(data[0..<(16 + length)])
        check[8] = 0
        check[9] = 0
        check[10] = 0
        check[11] = 0
        guard crc32(check) == recvCRC else { return nil }

        let eventType = readU32LE(data, at: 16)
        return (clientID, eventType, data[20..<(16 + length)])
    }
}
