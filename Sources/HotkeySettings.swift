import AppKit

@MainActor
final class HotkeySettingsController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var buttons: [HotkeyCenter.Action: NSButton] = [:]
    private var statusLabel: NSTextField?
    private var recording: HotkeyCenter.Action?
    private var monitor: Any?

    func show() {
        let window = ensureWindow()
        refresh()
        activateApp()
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        stopRecording(resumeHotkeys: true)
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let windowHeight = max(600, CGFloat(HotkeyCenter.Action.allCases.count * 38 + 152))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: windowHeight),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "快捷键"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = NSView()
        window.contentView = root

        let intro = NSTextField(wrappingLabelWithString: "点右侧按钮，再按下新的组合键。需要带上 ⌘、⌥ 或 ⌃；F1 到 F12 可以单独使用。按 Delete 清除，按 Esc 取消。")
        intro.font = NSFont.systemFont(ofSize: 12)
        intro.textColor = .secondaryLabelColor
        intro.translatesAutoresizingMaskIntoConstraints = false

        let rows = NSStackView()
        rows.orientation = .vertical
        rows.spacing = 8
        rows.alignment = .leading
        rows.translatesAutoresizingMaskIntoConstraints = false

        for action in HotkeyCenter.Action.allCases {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let title = NSTextField(labelWithString: action.title)
            title.font = NSFont.systemFont(ofSize: 13)
            title.translatesAutoresizingMaskIntoConstraints = false
            let button = NSButton(title: HotkeyCenter.shared.symbol(for: action), target: self, action: #selector(beginRecording(_:)))
            button.tag = Int(action.rawValue)
            button.bezelStyle = .rounded
            button.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
            button.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(title)
            row.addSubview(button)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalToConstant: 432),
                row.heightAnchor.constraint(equalToConstant: 30),
                title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                button.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 148),
                button.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
            ])
            rows.addArrangedSubview(row)
            buttons[action] = button
        }

        let status = NSTextField(labelWithString: "修改后会马上生效。")
        status.font = NSFont.systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.translatesAutoresizingMaskIntoConstraints = false
        statusLabel = status

        let reset = NSButton(title: "恢复默认", target: self, action: #selector(resetDefaults))
        reset.bezelStyle = .rounded
        reset.translatesAutoresizingMaskIntoConstraints = false
        let done = NSButton(title: "完成", target: self, action: #selector(closeWindow))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(intro)
        root.addSubview(rows)
        root.addSubview(status)
        root.addSubview(reset)
        root.addSubview(done)
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            intro.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            rows.topAnchor.constraint(equalTo: intro.bottomAnchor, constant: 16),
            rows.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            rows.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            status.trailingAnchor.constraint(lessThanOrEqualTo: reset.leadingAnchor, constant: -12),
            reset.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            reset.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -8),
            done.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            done.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
        ])

        self.window = window
        return window
    }

    private func refresh() {
        for (action, button) in buttons {
            if recording == action {
                button.title = "请按键…"
                button.contentTintColor = .controlAccentColor
                button.toolTip = "按 Esc 取消"
            } else if HotkeyCenter.shared.combo(for: action) == nil {
                button.title = "无"
                button.contentTintColor = nil
                button.toolTip = "未设置快捷键"
            } else {
                button.title = HotkeyCenter.shared.symbol(for: action)
                if HotkeyCenter.shared.isRejected(action) {
                    button.contentTintColor = .systemRed
                    button.toolTip = "系统没有接受这个快捷键，换一个试试"
                } else {
                    button.contentTintColor = nil
                    button.toolTip = "点此修改"
                }
            }
        }
    }

    @objc private func beginRecording(_ sender: NSButton) {
        guard let action = HotkeyCenter.Action(rawValue: UInt32(sender.tag)) else { return }
        stopRecording(resumeHotkeys: false)
        recording = action
        HotkeyCenter.shared.suspend()
        statusLabel?.stringValue = "正在设置「\(action.title)」"
        refresh()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard let action = recording else { return false }
        if event.keyCode == 53 {
            stopRecording(resumeHotkeys: true)
            statusLabel?.stringValue = "已取消"
            return true
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            HotkeyCenter.shared.setCombo(nil, for: action)
            recording = nil
            stopMonitor()
            statusLabel?.stringValue = "已清除「\(action.title)」的快捷键"
            refresh()
            return true
        }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let combo = HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: HotkeyCombo.carbon(from: modifiers))
        switch HotkeyCenter.shared.setCombo(combo, for: action) {
        case .applied:
            recording = nil
            stopMonitor()
            if HotkeyCenter.shared.isRejected(action) {
                statusLabel?.stringValue = "「\(combo.display)」没能注册，可能和系统快捷键冲突"
            } else {
                statusLabel?.stringValue = "「\(action.title)」已改为 \(combo.display)"
            }
            refresh()
        case .duplicate(let other):
            statusLabel?.stringValue = "\(combo.display) 已经用于「\(other.title)」"
        case .needsModifier:
            statusLabel?.stringValue = "请加上 ⌘、⌥ 或 ⌃，或直接使用 F1–F12"
        }
        return true
    }

    @objc private func resetDefaults() {
        stopRecording(resumeHotkeys: false)
        HotkeyCenter.shared.resetDefaults()
        statusLabel?.stringValue = "已恢复默认快捷键"
        refresh()
    }

    @objc private func closeWindow() {
        window?.close()
    }

    private func stopRecording(resumeHotkeys: Bool) {
        let wasRecording = recording != nil
        recording = nil
        stopMonitor()
        if wasRecording && resumeHotkeys {
            HotkeyCenter.shared.resume()
        }
        refresh()
    }

    private func stopMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
