import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var config = AppConfig.load()
    private var imu: SPUIMUReader?
    private var server: DSUServer?

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var refreshTimer: Timer?
    private var prefsController: PreferencesWindowController?

    private var isCalibrating = false
    private var lastError: String?

    private let statusMenuItem = NSMenuItem(title: "初始化中…", action: nil, keyEquivalent: "")
    private let clientsMenuItem = NSMenuItem(title: "等待游戏连接…", action: nil, keyEquivalent: "")
    private let accelMenuItem = NSMenuItem(title: "加速度: --", action: nil, keyEquivalent: "")
    private let gyroMenuItem = NSMenuItem(title: "陀螺仪: --", action: nil, keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "暂停服务", action: #selector(toggleService), keyEquivalent: "")
    private let calibrateMenuItem = NSMenuItem(
        title: "重新校准陀螺仪（静置 0.5 秒）",
        action: #selector(recalibrate),
        keyEquivalent: "r"
    )
    private let copyAddressMenuItem = NSMenuItem(
        title: "复制地址 (127.0.0.1:26760)",
        action: #selector(copyAddress),
        keyEquivalent: "c"
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()
        startService(calibrate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopService()
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "gyroscope", accessibilityDescription: "MacBook DSU") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "DSU"
            }
            button.toolTip = "MacBook DSU 体感桥接"
        }

        menu.delegate = self
        let monoFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        for item in [statusMenuItem, clientsMenuItem, accelMenuItem, gyroMenuItem] {
            item.isEnabled = false
        }
        accelMenuItem.attributedTitle = NSAttributedString(string: "加速度: --", attributes: [.font: monoFont])
        gyroMenuItem.attributedTitle = NSAttributedString(string: "陀螺仪: --", attributes: [.font: monoFont])

        toggleMenuItem.target = self
        calibrateMenuItem.target = self
        copyAddressMenuItem.target = self

        let prefsItem = NSMenuItem(title: "偏好设置…", action: #selector(openPreferences), keyEquivalent: ",")
        prefsItem.target = self

        let quitItem = NSMenuItem(title: "退出 MacBook DSU", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self

        menu.addItem(statusMenuItem)
        menu.addItem(clientsMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(accelMenuItem)
        menu.addItem(gyroMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(toggleMenuItem)
        menu.addItem(calibrateMenuItem)
        menu.addItem(copyAddressMenuItem)
        menu.addItem(prefsItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateMenuLabels()
    }

    private func startService(calibrate: Bool) {
        stopService()
        lastError = nil

        let reader = SPUIMUReader(rateHz: config.rateHz, accelAlpha: config.accelSmooth)
        do {
            try reader.start()
            let srv = try DSUServer(config: config, imu: reader)
            try srv.start()
            self.imu = reader
            self.server = srv

            if calibrate {
                runCalibration(on: reader)
            }
        } catch {
            reader.stop()
            self.imu = nil
            self.server = nil
            self.lastError = error.localizedDescription
        }
        updateMenuLabels()
    }

    private func stopService() {
        server?.stop()
        server = nil
        imu?.stop()
        imu = nil
        updateMenuLabels()
    }

    private func runCalibration(on reader: SPUIMUReader) {
        isCalibrating = true
        updateMenuLabels()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak reader] in
            _ = reader?.calibrate(duration: 0.5)
            DispatchQueue.main.async {
                self?.isCalibrating = false
                self?.updateMenuLabels()
            }
        }
    }

    private func updateMenuLabels() {
        let monoFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        copyAddressMenuItem.title = "复制地址 (\(config.host):\(config.port))"

        if let err = lastError {
            statusMenuItem.title = "⚠ 错误: \(err)"
            clientsMenuItem.title = "服务未运行"
            toggleMenuItem.title = "重新启动服务"
            calibrateMenuItem.isEnabled = false
            statusItem.button?.appearsDisabled = true
            return
        }

        if let srv = server {
            let snap = srv.statusSnapshot()
            let calTag = isCalibrating ? " · 正在校准…" : ""
            statusMenuItem.title = "● 运行中 · \(config.host):\(config.port) (Slot \(config.slot))\(calTag)"
            if snap.clientCount > 0 {
                clientsMenuItem.title = String(
                    format: "已连接客户端: %d · IMU %.0f Hz",
                    snap.clientCount,
                    snap.imuHz
                )
            } else {
                clientsMenuItem.title = String(format: "等待游戏连接… (IMU %.0f Hz)", snap.imuHz)
            }

            let accText = String(
                format: "加速度: (%+.3f, %+.3f, %+.3f) g",
                snap.accel.x,
                snap.accel.y,
                snap.accel.z
            )
            let gyroText = String(
                format: "陀螺仪: (%+.2f, %+.2f, %+.2f) °/s",
                snap.gyro.x,
                snap.gyro.y,
                snap.gyro.z
            )
            accelMenuItem.attributedTitle = NSAttributedString(string: accText, attributes: [.font: monoFont])
            gyroMenuItem.attributedTitle = NSAttributedString(string: gyroText, attributes: [.font: monoFont])

            toggleMenuItem.title = "暂停服务"
            calibrateMenuItem.isEnabled = !isCalibrating
            statusItem.button?.appearsDisabled = false
        } else {
            statusMenuItem.title = "○ 已暂停 · \(config.host):\(config.port)"
            clientsMenuItem.title = "服务已暂停"
            accelMenuItem.attributedTitle = NSAttributedString(string: "加速度: --", attributes: [.font: monoFont])
            gyroMenuItem.attributedTitle = NSAttributedString(string: "陀螺仪: --", attributes: [.font: monoFont])
            toggleMenuItem.title = "启动服务"
            calibrateMenuItem.isEnabled = false
            statusItem.button?.appearsDisabled = true
        }
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        updateMenuLabels()
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.updateMenuLabels()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: - Actions

    @objc private func toggleService() {
        if server != nil {
            stopService()
        } else {
            startService(calibrate: true)
        }
    }

    @objc private func recalibrate() {
        guard let reader = imu, !isCalibrating else { return }
        runCalibration(on: reader)
    }

    @objc private func copyAddress() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("\(config.host):\(config.port)", forType: .string)
    }

    @objc private func openPreferences() {
        if prefsController == nil {
            prefsController = PreferencesWindowController(config: config) { [weak self] newCfg in
                guard let self else { return }
                self.config = newCfg
                self.startService(calibrate: true)
            }
        } else {
            prefsController?.updateConfig(config)
        }
        NSApp.activate(ignoringOtherApps: true)
        prefsController?.showWindow(nil)
        prefsController?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
