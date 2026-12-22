import AppKit

@MainActor
final class HUD {
    static let shared = HUD()

    private var panel: NSPanel?
    private var label: NSTextField?
    private var hideWork: DispatchWorkItem?

    /// 录屏时用来把提示条从画面里排除。
    var windowNumber: Int? { panel?.windowNumber }

    func show(_ text: String) {
        let panel = ensurePanel()
        label?.stringValue = text
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let width = min(560, (text as NSString).size(withAttributes: [.font: font]).width + 36)
        guard let screen = ScreenLocator.underMouse() ?? NSScreen.screens.first else { return }
        let size = NSSize(width: max(180, width), height: 38)
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 12
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak panel] in
            panel?.orderOut(nil)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none

        let root = NSView()
        root.appearance = NSAppearance(named: .darkAqua)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        root.layer?.cornerRadius = 10
        panel.contentView = root

        let label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            label.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        self.panel = panel
        self.label = label
        return panel
    }
}
