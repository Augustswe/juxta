import AppKit
import Carbon
import Foundation

extension Notification.Name {
    static let pinHotkeysChanged = Notification.Name("pinHotkeysChanged")
}

struct HotkeyCombo: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    var display: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        text += HotkeyKeyNames.name(for: keyCode)
        return text
    }

    static func carbon(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var value: UInt32 = 0
        if flags.contains(.command) { value |= UInt32(cmdKey) }
        if flags.contains(.shift) { value |= UInt32(shiftKey) }
        if flags.contains(.option) { value |= UInt32(optionKey) }
        if flags.contains(.control) { value |= UInt32(controlKey) }
        return value
    }

    var hasCommandModifier: Bool {
        modifiers & UInt32(cmdKey | optionKey | controlKey) != 0
    }
}

enum HotkeyUpdate: Equatable {
    case applied
    case duplicate(HotkeyCenter.Action)
    case needsModifier
}

/// 全局快捷键。用户改过的组合会记在本机，没改过的用默认值。
final class HotkeyCenter {
    static let shared = HotkeyCenter()

    enum Action: UInt32, CaseIterable {
        case pin = 1
        case capture = 2
        case captureBlock = 12
        case captureScreen = 7
        case record = 8
        case passThrough = 3
        case opacityDown = 4
        case opacityUp = 5
        case toggleHidden = 6
        case quickNote = 9
        case collectToNote = 10
        case translatePanel = 11

        var title: String {
            switch self {
            case .pin: return "贴上最近的图片"
            case .capture: return "截图（整窗或框选）"
            case .captureBlock: return "区块截图（分栏与卡片）"
            case .captureScreen: return "截取整个屏幕"
            case .record: return "开始或停止录制屏幕"
            case .passThrough: return "鼠标穿透"
            case .opacityDown: return "降低透明度"
            case .opacityUp: return "提高透明度"
            case .toggleHidden: return "隐藏或显示全部贴图"
            case .quickNote: return "打开或隐藏速记"
            case .collectToNote: return "复制选中内容记到速记"
            case .translatePanel: return "打开或隐藏翻译面板"
            }
        }

        var defaultCombo: HotkeyCombo {
            let modifiers = UInt32(cmdKey | optionKey)
            switch self {
            case .pin: return HotkeyCombo(keyCode: 0x09, modifiers: modifiers)
            case .capture: return HotkeyCombo(keyCode: 0x00, modifiers: modifiers)
            case .captureBlock: return HotkeyCombo(keyCode: 0x13, modifiers: modifiers)
            case .captureScreen: return HotkeyCombo(keyCode: 0x14, modifiers: modifiers)
            case .record: return HotkeyCombo(keyCode: 0x0F, modifiers: modifiers)
            case .passThrough: return HotkeyCombo(keyCode: 0x11, modifiers: modifiers)
            case .opacityDown: return HotkeyCombo(keyCode: 0x21, modifiers: modifiers)
            case .opacityUp: return HotkeyCombo(keyCode: 0x1E, modifiers: modifiers)
            case .toggleHidden: return HotkeyCombo(keyCode: 0x2A, modifiers: modifiers)
            case .quickNote: return HotkeyCombo(keyCode: 0x2D, modifiers: modifiers)
            case .collectToNote: return HotkeyCombo(keyCode: 0x28, modifiers: modifiers)
            case .translatePanel: return HotkeyCombo(keyCode: 0x03, modifiers: modifiers)
            }
        }
    }

    var onFire: ((UInt32) -> Void)?
    private(set) var failedActions = Set<Action>()
    var failed: Bool { !failedActions.isEmpty }

    private var records: [UInt32: Record] = [:]
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var recordingEscapeRef: EventHotKeyRef?
    private var onRecordingEscape: (() -> Void)?
    private let recordingEscapeID: UInt32 = 0xFFFF_FFFE
    private var handlerRef: EventHandlerRef?
    private var suspended = false
    private let defaultsKey = "hotkeyBindings"

    private struct Record: Codable {
        var enabled: Bool
        var keyCode: UInt32
        var modifiers: UInt32
    }

    private init() {
        load()
    }

    func combo(for action: Action) -> HotkeyCombo? {
        if let record = records[action.rawValue] {
            guard record.enabled else { return nil }
            return HotkeyCombo(keyCode: record.keyCode, modifiers: record.modifiers)
        }
        return action.defaultCombo
    }

    func symbol(for action: Action) -> String {
        combo(for: action)?.display ?? "未设置"
    }

    func isRejected(_ action: Action) -> Bool {
        failedActions.contains(action)
    }

    func register() {
        installHandlerIfNeeded()
        reregister(notify: false)
    }

    func unregister() {
        unregisterHotkeys()
        unregisterRecordingEscape()
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }

    /// 录屏期间临时接管 Esc：按下即结束录制。
    func registerRecordingEscape(_ handler: @escaping () -> Void) {
        unregisterRecordingEscape()
        installHandlerIfNeeded()
        onRecordingEscape = handler
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: fourCharCode("PIN1"), id: recordingEscapeID)
        let status = RegisterEventHotKey(53, 0, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            recordingEscapeRef = ref
        } else {
            onRecordingEscape = nil
        }
    }

    func unregisterRecordingEscape() {
        if let ref = recordingEscapeRef {
            UnregisterEventHotKey(ref)
            recordingEscapeRef = nil
        }
        onRecordingEscape = nil
    }

    /// 录制新快捷键时先卸下全局热键，按键才能进到设置窗口。
    func suspend() {
        suspended = true
        unregisterHotkeys()
    }

    func resume() {
        suspended = false
        reregister(notify: false)
    }

    @discardableResult
    func setCombo(_ combo: HotkeyCombo?, for action: Action) -> HotkeyUpdate {
        if let combo {
            guard combo.hasCommandModifier || HotkeyKeyNames.isFunctionKey(combo.keyCode) else {
                return .needsModifier
            }
            if let other = Action.allCases.first(where: { $0 != action && self.combo(for: $0) == combo }) {
                return .duplicate(other)
            }
            records[action.rawValue] = Record(enabled: true, keyCode: combo.keyCode, modifiers: combo.modifiers)
        } else {
            records[action.rawValue] = Record(enabled: false, keyCode: 0, modifiers: 0)
        }
        suspended = false
        save()
        reregister(notify: true)
        return .applied
    }

    func resetDefaults() {
        records.removeAll()
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        suspended = false
        reregister(notify: true)
    }

    fileprivate func dispatch(_ id: UInt32) {
        if id == recordingEscapeID {
            onRecordingEscape?()
            return
        }
        onFire?(id)
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            hotkeyEventHandler,
            1,
            &eventType,
            nil,
            &handlerRef
        )
    }

    private func reregister(notify: Bool) {
        unregisterHotkeys()
        failedActions.removeAll()
        guard !suspended else {
            if notify { NotificationCenter.default.post(name: .pinHotkeysChanged, object: nil) }
            return
        }
        installHandlerIfNeeded()
        for action in Action.allCases {
            guard let combo = combo(for: action) else { continue }
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: fourCharCode("PIN1"), id: action.rawValue)
            let status = RegisterEventHotKey(
                combo.keyCode,
                combo.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
            } else {
                failedActions.insert(action)
            }
        }
        if notify {
            NotificationCenter.default.post(name: .pinHotkeysChanged, object: nil)
        }
    }

    private func unregisterHotkeys() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let payload = try? JSONDecoder().decode([String: Record].self, from: data) else { return }
        for (key, record) in payload {
            if let id = UInt32(key) {
                records[id] = record
            }
        }
    }

    private func save() {
        let payload = Dictionary(uniqueKeysWithValues: records.map { (String($0.key), $0.value) })
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    private func fourCharCode(_ string: String) -> OSType {
        var result: OSType = 0
        for scalar in string.unicodeScalars.prefix(4) {
            result = (result << 8) + OSType(scalar.value)
        }
        return result
    }
}

private enum HotkeyKeyNames {
    static func name(for keyCode: UInt32) -> String {
        names[keyCode] ?? "键\(keyCode)"
    }

    static func isFunctionKey(_ keyCode: UInt32) -> Bool {
        functionKeys.contains(keyCode)
    }

    private static let functionKeys: Set<UInt32> = [
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D,
        0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A,
    ]

    private static let names: [UInt32: String] = [
        0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G",
        0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V", 0x0B: "B", 0x0C: "Q",
        0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T", 0x12: "1",
        0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=",
        0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1E: "]",
        0x1F: "O", 0x20: "U", 0x21: "[", 0x22: "I", 0x23: "P", 0x25: "L",
        0x26: "J", 0x27: "'", 0x28: "K", 0x29: ";", 0x2A: "\\", 0x2B: ",",
        0x2C: "/", 0x2D: "N", 0x2E: "M", 0x2F: ".", 0x32: "`",
        0x24: "↩", 0x30: "⇥", 0x31: "空格", 0x33: "⌫", 0x35: "⎋",
        0x73: "↖", 0x77: "↘", 0x74: "⇞", 0x79: "⇟", 0x75: "⌦",
        0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5",
        0x61: "F6", 0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10",
        0x67: "F11", 0x6F: "F12", 0x69: "F13", 0x6B: "F14", 0x71: "F15",
        0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20",
    ]
}

private func hotkeyEventHandler(
    _ call: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return noErr }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    if status == noErr {
        let id = hotKeyID.id
        DispatchQueue.main.async {
            HotkeyCenter.shared.dispatch(id)
        }
    }
    return noErr
}
