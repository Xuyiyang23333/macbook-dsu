import Cocoa

final class PreferencesWindowController: NSWindowController {
    private var config: AppConfig
    private let onApply: (AppConfig) -> Void

    private let hostField = NSTextField()
    private let portField = NSTextField()
    private let slotPopup = NSPopUpButton()
    private let rateField = NSTextField()
    private let accelAxesField = NSTextField()
    private let gyroAxesField = NSTextField()
    private let deadzoneField = NSTextField()
    private let smoothField = NSTextField()
    private let scaleField = NSTextField()

    init(config: AppConfig, onApply: @escaping (AppConfig) -> Void) {
        self.config = config
        self.onApply = onApply

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 370),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "MacBook DSU 偏好设置"
        win.center()
        win.isReleasedWhenClosed = false
        super.init(window: win)

        buildUI(in: win)
        populate(from: config)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateConfig(_ newConfig: AppConfig) {
        self.config = newConfig
        populate(from: newConfig)
    }

    private func buildUI(in win: NSWindow) {
        guard let content = win.contentView else { return }

        let grid = NSGridView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.xPlacement = .fill
        grid.yPlacement = .center

        slotPopup.addItems(withTitles: ["0", "1", "2", "3"])

        let rows: [(String, NSView)] = [
            ("监听地址 (Host):", hostField),
            ("UDP 端口 (Port):", portField),
            ("DSU 槽位 (Slot):", slotPopup),
            ("采样与推流频率 (Hz):", rateField),
            ("加速度计轴向:", accelAxesField),
            ("陀螺仪轴向:", gyroAxesField),
            ("陀螺仪死区 (°/s):", deadzoneField),
            ("加速度计平滑 (0.01–1):", smoothField),
            ("陀螺仪灵敏度倍率:", scaleField),
        ]

        for (title, control) in rows {
            let label = NSTextField(labelWithString: title)
            label.alignment = .right
            label.font = .systemFont(ofSize: 13)
            grid.addRow(with: [label, control])
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 165

        let resetBtn = NSButton(title: "恢复默认", target: self, action: #selector(onReset))
        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(onCancel))
        let applyBtn = NSButton(title: "保存并应用", target: self, action: #selector(onSave))
        applyBtn.keyEquivalent = "\r"

        let btnStack = NSStackView(views: [resetBtn, NSView(), cancelBtn, applyBtn])
        btnStack.translatesAutoresizingMaskIntoConstraints = false
        btnStack.orientation = .horizontal
        btnStack.spacing = 8

        content.addSubview(grid)
        content.addSubview(btnStack)

        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),

            btnStack.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 18),
            btnStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            btnStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            btnStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
    }

    private func populate(from cfg: AppConfig) {
        hostField.stringValue = cfg.host
        portField.stringValue = String(cfg.port)
        slotPopup.selectItem(at: max(0, min(3, cfg.slot)))
        rateField.stringValue = String(cfg.rateHz)
        accelAxesField.stringValue = cfg.accelAxes
        gyroAxesField.stringValue = cfg.gyroAxes
        deadzoneField.stringValue = String(cfg.gyroDeadzone)
        smoothField.stringValue = String(cfg.accelSmooth)
        scaleField.stringValue = String(cfg.gyroScale)
    }

    private func showValidationError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "设置无效"
        alert.informativeText = message
        alert.alertStyle = .warning
        if let win = window {
            alert.beginSheetModal(for: win)
        } else {
            alert.runModal()
        }
    }

    @objc private func onReset() {
        let d = AppConfig.defaultConfig
        populate(from: d)
    }

    @objc private func onCancel() {
        window?.close()
    }

    @objc private func onSave() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            showValidationError("监听地址不能为空。")
            return
        }
        guard let port = Int(portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port)
        else {
            showValidationError("端口必须是 1 到 65535 之间的整数。")
            return
        }
        guard let rate = Int(rateField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              (20...500).contains(rate)
        else {
            showValidationError("频率必须是 20 到 500 Hz 之间的整数。")
            return
        }
        let accelAxes = accelAxesField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let gyroAxes = gyroAxesField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try AxisMapper(spec: accelAxes)
            _ = try AxisMapper(spec: gyroAxes)
        } catch {
            showValidationError(error.localizedDescription)
            return
        }
        guard let dz = Double(deadzoneField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              dz >= 0, dz <= 20
        else {
            showValidationError("陀螺仪死区必须在 0 到 20 °/s 之间。")
            return
        }
        guard let smooth = Double(smoothField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              smooth > 0, smooth <= 1
        else {
            showValidationError("加速度计平滑系数必须在 (0, 1] 之间。")
            return
        }
        guard let scale = Double(scaleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              scale > 0, scale <= 10
        else {
            showValidationError("陀螺仪灵敏度倍率必须在 (0, 10] 之间。")
            return
        }

        let updated = AppConfig(
            host: host,
            port: port,
            slot: slotPopup.indexOfSelectedItem,
            rateHz: rate,
            accelAxes: accelAxes,
            gyroAxes: gyroAxes,
            gyroDeadzone: dz,
            accelSmooth: smooth,
            gyroScale: scale
        )
        updated.save()
        self.config = updated
        window?.close()
        onApply(updated)
    }
}
