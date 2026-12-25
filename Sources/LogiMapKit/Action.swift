import AppKit

public struct KeyCombo: Codable, Hashable {
    public var keyCode: UInt16
    /// CGEventFlags bits.
    public var flags: UInt64
    public var label: String
}

public enum SystemAction: String, Codable, CaseIterable, Identifiable {
    case previousDesktop, nextDesktop, missionControl, appExpose, showDesktop
    case back, forward, middleClick
    case playPause, nextTrack, previousTrack, volumeUp, volumeDown, mute

    public var id: String { rawValue }

    static let windows: [SystemAction] = [.previousDesktop, .nextDesktop, .missionControl, .appExpose, .showDesktop]
    static let volume: [SystemAction] = [.volumeUp, .volumeDown, .mute]

    var title: String {
        switch self {
        case .previousDesktop: "Desktop to the left"
        case .nextDesktop: "Desktop to the right"
        case .missionControl: "Mission Control"
        case .appExpose: "App Exposé"
        case .showDesktop: "Show Desktop"
        case .back: "Back (⌘[)"
        case .forward: "Forward (⌘])"
        case .middleClick: "Middle click"
        case .playPause: "Play / Pause"
        case .nextTrack: "Next track"
        case .previousTrack: "Previous track"
        case .volumeUp: "Volume up"
        case .volumeDown: "Volume down"
        case .mute: "Mute"
        }
    }

    /// These imitate key presses or clicks, which macOS only allows with Accessibility.
    static let simulatingInput: [SystemAction] = [.back, .forward, .middleClick, .playPause, .nextTrack, .previousTrack]
    func needsAccessibility(_ method: DesktopMethod) -> Bool {
        Self.simulatingInput.contains(self) || (method == .keyboard && hotKey != nil)
    }

    /// The macOS shortcut for this action, used by `DesktopMethod.keyboard`.
    var hotKey: SystemHotKey? {
        switch self {
        case .previousDesktop: .init(id: 79, keyCode: 123)
        case .nextDesktop: .init(id: 81, keyCode: 124)
        case .missionControl: .init(id: 32, keyCode: 126)
        case .appExpose: .init(id: 33, keyCode: 125)
        case .showDesktop: .init(id: 36, keyCode: 103, flags: .maskSecondaryFn)
        default: nil
        }
    }
}

/// A shortcut from System Settings › Keyboard › Keyboard Shortcuts. The user may have
/// rebound or disabled it, so the live value is read instead of assuming ⌃←/⌃→.
struct SystemHotKey {
    let id: Int
    let keyCode: UInt16
    var flags: CGEventFlags = [.maskControl, .maskSecondaryFn]

    /// nil when the shortcut is turned off.
    func resolve(in table: [String: Any] = Self.liveTable()) -> KeyCombo? {
        let fallback = KeyCombo(keyCode: keyCode, flags: flags.rawValue, label: "")
        guard let entry = table[String(id)] as? [String: Any] else { return fallback }
        if let enabled = entry["enabled"] as? NSNumber, !enabled.boolValue { return nil }
        guard let value = entry["value"] as? [String: Any],
              let parameters = value["parameters"] as? [NSNumber], parameters.count == 3 else { return fallback }
        let code = parameters[1].intValue
        guard (0..<0xFFFF).contains(code) else { return nil }
        return KeyCombo(keyCode: UInt16(code), flags: parameters[2].uint64Value, label: "")
    }

    static func liveTable() -> [String: Any] {
        let domain = "com.apple.symbolichotkeys" as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain) as? [String: Any] ?? [:]
    }
}

public enum Action: Codable, Hashable {
    case none
    case system(SystemAction)
    case shortcut(KeyCombo?)
    case openApp(String?)

    var isAssigned: Bool {
        switch self {
        case .none, .shortcut(nil), .openApp(nil): false
        default: true
        }
    }

    func needsAccessibility(_ method: DesktopMethod) -> Bool {
        switch self {
        case .system(let action): action.needsAccessibility(method)
        case .shortcut(let combo): combo != nil
        case .none, .openApp: false
        }
    }

    /// Explains why this action would do nothing, if so.
    func problem(_ method: DesktopMethod, accessibility: Bool) -> String? {
        guard needsAccessibility(method) else { return nil }
        if !accessibility { return "Does nothing until Accessibility is allowed." }
        if case .system(let action) = self, let hotKey = action.hotKey, hotKey.resolve() == nil {
            return "This shortcut is turned off in System Settings › Keyboard › Keyboard Shortcuts."
        }
        return nil
    }

    @MainActor func perform(_ method: DesktopMethod) {
        // Checked first so macOS never shows its own permission prompt mid-gesture.
        if needsAccessibility(method), !AXIsProcessTrusted() { return }
        switch self {
        case .none, .shortcut(nil), .openApp(nil):
            break
        case .shortcut(let combo?):
            Self.type(combo)
        case .openApp(let path?):
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init())
        case .system(let action):
            if method == .keyboard, let hotKey = action.hotKey {
                if let combo = hotKey.resolve() { Self.type(combo) }
                return
            }
            switch action {
            case .previousDesktop: Desktops.shared.move(by: -1)
            case .nextDesktop: Desktops.shared.move(by: 1)
            case .missionControl: Desktops.shared.show(.missionControl)
            case .appExpose: Desktops.shared.show(.appExpose)
            case .showDesktop: Desktops.shared.show(.showDesktop)
            case .volumeUp: SystemVolume.change(by: 1.0 / 16)
            case .volumeDown: SystemVolume.change(by: -1.0 / 16)
            case .mute: SystemVolume.toggleMute()
            case .back: Self.type(KeyCombo(keyCode: 33, flags: CGEventFlags.maskCommand.rawValue, label: ""))
            case .forward: Self.type(KeyCombo(keyCode: 30, flags: CGEventFlags.maskCommand.rawValue, label: ""))
            case .middleClick: Self.middleClick()
            case .playPause: Self.pressMediaKey(16) // NX_KEYTYPE_* from IOKit/hidsystem/ev_keymap.h
            case .nextTrack: Self.pressMediaKey(17)
            case .previousTrack: Self.pressMediaKey(18)
            }
        }
    }

    private static func type(_ combo: KeyCombo) {
        let source = CGEventSource(stateID: .hidSystemState)
        let flags = CGEventFlags(rawValue: combo.flags)
        func post(_ key: CGKeyCode, down: Bool, flags: CGEventFlags) {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
        // Press the modifier keys too: the window server ignores some shortcuts sent as bare flags.
        let modifiers: [(CGEventFlags, CGKeyCode)] = [
            (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55),
        ].filter { flags.contains($0.0) }
        var held: CGEventFlags = []
        for (flag, key) in modifiers {
            held.insert(flag)
            post(key, down: true, flags: held)
        }
        post(combo.keyCode, down: true, flags: flags)
        post(combo.keyCode, down: false, flags: flags)
        for (flag, key) in modifiers.reversed() {
            held.remove(flag)
            post(key, down: false, flags: held)
        }
    }

    private static func middleClick() {
        guard let position = CGEvent(source: nil)?.location else { return }
        for type in [CGEventType.otherMouseDown, .otherMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: .center)?
                .post(tap: .cghidEventTap)
        }
    }

    private static func pressMediaKey(_ key: Int) {
        for state in [0xA, 0xB] { // down, up
            NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: UInt(state << 8)),
                timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                data1: (key << 16) | (state << 8), data2: -1
            )?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
