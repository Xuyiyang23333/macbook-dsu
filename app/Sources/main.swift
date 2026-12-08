import Cocoa
import Darwin
import Foundation

private func runHeadless(_ args: [String]) -> Int32 {
    var cfg = AppConfig.defaultConfig
    var calibrate = true

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--headless":
            break
        case "--no-calibrate":
            calibrate = false
        case "--host":
            i += 1
            if i < args.count { cfg.host = args[i] }
        case "--port":
            i += 1
            if i < args.count, let v = Int(args[i]) { cfg.port = v }
        case "--slot":
            i += 1
            if i < args.count, let v = Int(args[i]) { cfg.slot = v }
        case "--rate":
            i += 1
            if i < args.count, let v = Int(args[i]) { cfg.rateHz = v }
        default:
            break
        }
        i += 1
    }

    let reader = SPUIMUReader(rateHz: cfg.rateHz, accelAlpha: cfg.accelSmooth)
    do {
        try reader.start()
        if calibrate {
            _ = reader.calibrate(duration: 0.5)
        }
        let server = try DSUServer(config: cfg, imu: reader)
        try server.start()

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let shutdown = {
            server.stop()
            reader.stop()
            exit(0)
        }
        termSrc.setEventHandler(handler: shutdown)
        intSrc.setEventHandler(handler: shutdown)
        termSrc.resume()
        intSrc.resume()

        dispatchMain()
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        reader.stop()
        return 1
    }
}

let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.contains("--headless") {
    exit(runHeadless(cliArgs))
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
