import Foundation

struct AppConfig: Equatable {
    var host: String
    var port: Int
    var slot: Int
    var rateHz: Int
    var accelAxes: String
    var gyroAxes: String
    var gyroDeadzone: Double
    var accelSmooth: Double
    var gyroScale: Double

    static let defaultConfig = AppConfig(
        host: "127.0.0.1",
        port: 26760,
        slot: 0,
        rateHz: 200,
        accelAxes: "x,y,z",
        gyroAxes: "x,z,-y",
        gyroDeadzone: 0.4,
        accelSmooth: 0.25,
        gyroScale: 1.0
    )

    private enum Keys {
        static let host = "host"
        static let port = "port"
        static let slot = "slot"
        static let rateHz = "rateHz"
        static let accelAxes = "accelAxes"
        static let gyroAxes = "gyroAxes"
        static let gyroDeadzone = "gyroDeadzone"
        static let accelSmooth = "accelSmooth"
        static let gyroScale = "gyroScale"
    }

    static func load(from defaults: UserDefaults = .standard) -> AppConfig {
        let d = AppConfig.defaultConfig
        return AppConfig(
            host: defaults.string(forKey: Keys.host) ?? d.host,
            port: defaults.object(forKey: Keys.port) as? Int ?? d.port,
            slot: defaults.object(forKey: Keys.slot) as? Int ?? d.slot,
            rateHz: defaults.object(forKey: Keys.rateHz) as? Int ?? d.rateHz,
            accelAxes: defaults.string(forKey: Keys.accelAxes) ?? d.accelAxes,
            gyroAxes: defaults.string(forKey: Keys.gyroAxes) ?? d.gyroAxes,
            gyroDeadzone: defaults.object(forKey: Keys.gyroDeadzone) as? Double ?? d.gyroDeadzone,
            accelSmooth: defaults.object(forKey: Keys.accelSmooth) as? Double ?? d.accelSmooth,
            gyroScale: defaults.object(forKey: Keys.gyroScale) as? Double ?? d.gyroScale
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(host, forKey: Keys.host)
        defaults.set(port, forKey: Keys.port)
        defaults.set(slot, forKey: Keys.slot)
        defaults.set(rateHz, forKey: Keys.rateHz)
        defaults.set(accelAxes, forKey: Keys.accelAxes)
        defaults.set(gyroAxes, forKey: Keys.gyroAxes)
        defaults.set(gyroDeadzone, forKey: Keys.gyroDeadzone)
        defaults.set(accelSmooth, forKey: Keys.accelSmooth)
        defaults.set(gyroScale, forKey: Keys.gyroScale)
    }

    static func resetDefaults(in defaults: UserDefaults = .standard) -> AppConfig {
        let d = AppConfig.defaultConfig
        d.save(to: defaults)
        return d
    }
}
