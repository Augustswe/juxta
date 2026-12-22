import AppKit
import ApplicationServices

/// 判断当前焦点是不是输入框。全局快捷键会先被本应用吃掉，所以在输入框里要自己再发一次 ⌘V。
@MainActor
enum FocusContext {
    static func focusedElementIsTextInput() -> Bool {
        guard trusted() else { return false }
        let system = AXUIElementCreateSystemWide()
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw else { return false }
        return isTextInput(raw as! AXUIElement)
    }

    static func pasteCommandV() {
        postCommand(key: 0x09)
    }

    /// 替前台应用按一次 ⌘C，用来把选中的内容记到速记。
    static func copyCommandC() {
        postCommand(key: 0x08)
    }

    private static func postCommand(key: CGKeyCode) {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    static func requestAccessibilityPrompt() {
        guard !AXIsProcessTrusted() else { return }
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [prompt: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    static func trusted(prompt message: String = "要在输入框里贴图，请在「辅助功能」中允许贴图工具。这次先贴到窗口上。") -> Bool {
        if AXIsProcessTrusted() { return true }
        let key = "didPromptAccessibility"
        if !UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.set(true, forKey: key)
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [prompt: true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
            HUD.shared.show(message)
        }
        return AXIsProcessTrusted()
    }

    private static func isTextInput(_ element: AXUIElement) -> Bool {
        let role = stringAttribute(kAXRoleAttribute as CFString, of: element)
        switch role {
        case kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField":
            return true
        default:
            return false
        }
    }

    private static func stringAttribute(_ name: CFString, of element: AXUIElement) -> String {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &raw) == .success else { return "" }
        return raw as? String ?? ""
    }
}
