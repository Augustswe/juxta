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
        let source = CGEventSource(stateID: .combinedSessionState)
        let key: CGKeyCode = 0x09
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func trusted() -> Bool {
        if AXIsProcessTrusted() { return true }
        let key = "didPromptAccessibility"
        if !UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.set(true, forKey: key)
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [prompt: true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
            HUD.shared.show("要在输入框里贴图，请在「辅助功能」中允许贴图工具。这次先贴到窗口上。")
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
