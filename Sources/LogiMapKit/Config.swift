import Foundation

/// Remappable buttons on the MX Master 3. Raw values are Logitech control IDs.
/// Left and right click are left out: the mouse doesn't allow diverting them.
public enum MouseButton: UInt16, Codable, CaseIterable, Identifiable {
    case thumb = 0x00C3
    case back = 0x0053
    case forward = 0x0056
    case middle = 0x0052
    case wheelMode = 0x00C4

    public var id: UInt16 { rawValue }
    var title: String {
        switch self {
        case .thumb: "Thumb"
        case .back: "Back"
        case .forward: "Forward"
        case .middle: "Middle"
        case .wheelMode: "Wheel mode"
        }
    }
    var location: String {
        switch self {
        case .thumb: "The hidden button under the thumb rest."
        case .back: "The rear side button above the thumb rest."
        case .forward: "The front side button above the thumb rest."
        case .middle: "Pressing the scroll wheel."
        case .wheelMode: "The button behind the scroll wheel. Normally switches between ratchet and free spin."
        }
    }
}

public enum Gesture: String, Codable, CaseIterable, Identifiable {
    case click, left, right, up, down

    public var id: String { rawValue }
    var title: String {
        switch self {
        case .click: "Click"
        case .left: "Hold + move left"
        case .right: "Hold + move right"
        case .up: "Hold + move up"
        case .down: "Hold + move down"
        }
    }
    var symbol: String {
        switch self {
        case .click: "cursorarrow.click"
        case .left: "arrow.left"
        case .right: "arrow.right"
        case .up: "arrow.up"
        case .down: "arrow.down"
        }
    }
}

public struct ButtonMapping: Codable, Equatable {
    /// When false the button is left alone and keeps its normal behaviour.
    public var customized: Bool
    public var actions: [String: Action]

    public subscript(gesture: Gesture) -> Action {
        get { actions[gesture.rawValue] ?? .none }
        set { actions[gesture.rawValue] = newValue }
    }

    var hasSwipes: Bool { Gesture.allCases.contains { $0 != .click && self[$0].isAssigned } }

    static func standard(for button: MouseButton) -> ButtonMapping {
        switch button {
        case .thumb:
            ButtonMapping(customized: true, actions: [
                Gesture.click.rawValue: .system(.missionControl),
                Gesture.left.rawValue: .system(.previousDesktop),
                Gesture.right.rawValue: .system(.nextDesktop),
                Gesture.up.rawValue: .system(.missionControl),
                Gesture.down.rawValue: .system(.appExpose),
            ])
        // Start from the button's usual job, so customizing only adds to it.
        case .back: ButtonMapping(customized: false, actions: [Gesture.click.rawValue: .system(.back)])
        case .forward: ButtonMapping(customized: false, actions: [Gesture.click.rawValue: .system(.forward)])
        case .middle: ButtonMapping(customized: false, actions: [Gesture.click.rawValue: .system(.middleClick)])
        case .wheelMode: ButtonMapping(customized: false, actions: [:])
        }
    }
}

/// How desktop switching, Mission Control, App Exposé and Show Desktop are triggered.
public enum DesktopMethod: String, Codable, CaseIterable, Identifiable {
    /// LogiMap asks macOS directly. No permission needed.
    case direct
    /// Presses the shortcuts from System Settings, which needs Accessibility.
    case keyboard

    public var id: String { rawValue }
    var title: String {
        switch self {
        case .direct: "LogiMap (no permission)"
        case .keyboard: "Keyboard shortcuts (Accessibility)"
        }
    }
}

/// How the main scroll wheel turns.
public enum WheelMode: Codable, Equatable {
    /// Ratchet that lets go when flicked faster than the threshold (1...49).
    case automatic(Int)
    case ratchet
    case freeSpin
}

/// Settings to keep on the mouse itself; nil leaves the mouse's own value alone.
struct MousePreferences: Equatable {
    var dpi: Int?
    var wheel: WheelMode?
    var thumbWheelReversed: Bool?
}

/// One particular mouse, not just its model.
struct KnownMouse: Codable, Hashable {
    /// The mouse's own unit ID, or its name if it has none.
    let id: String
    let name: String

    init(unitID: String?, name: String) {
        self.name = Self.modelName(name)
        id = unitID ?? self.name
    }

    /// Receivers report "Wireless Mouse MX Master 3".
    static func modelName(_ name: String) -> String {
        name.hasPrefix("Wireless Mouse ") ? String(name.dropFirst("Wireless Mouse ".count)) : name
    }
}

/// When the menu bar icon is there. Without it the app runs invisibly in the background.
public enum IconVisibility: String, Codable, CaseIterable, Identifiable {
    case always, anyMouse, specificMouse, never

    public var id: Self { self }
    var title: String {
        switch self {
        case .always: "Always"
        case .anyMouse: "With any connected mouse"
        case .specificMouse: "With specific mice"
        case .never: "Never"
        }
    }
}

public struct Config: Codable, Equatable {
    public var enabled = true
    public var iconVisibility = IconVisibility.always
    /// The mice `specificMouse` waits for, by ID; any one of them is enough.
    public var iconMice: Set<String> = []
    /// Mice seen so far, so that one can be chosen while it's away.
    var knownMice: [KnownMouse] = []
    public var iconColor = IconColorMode.standard
    public var batteryThresholds = BatteryThresholds()
    /// The icon always gets a bolt while charging; this adds a color.
    public var chargingChangesColor = true
    public var batteryColors = BatteryColors()
    /// Off: the bolt on a colored icon is grey, to suit a light or dark menu bar.
    public var colorsBolt = false
    /// States in which the icon slowly pulses.
    var pulsing: Set<BatteryLevel> = []
    /// Distance, in raw sensor counts, before a movement becomes a swipe.
    public var threshold = 80.0
    public var desktopMethod = DesktopMethod.direct
    /// Pointer sensitivity to set on the mouse; nil leaves the mouse's own value alone.
    public var dpi: Int?
    public var wheel: WheelMode?
    public var thumbWheelReversed: Bool?
    private var mappings: [String: ButtonMapping] = [:]

    public init() {}

    /// Missing keys keep their defaults, so settings saved by older versions still load.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        iconVisibility = (try? values.decode(IconVisibility.self, forKey: .iconVisibility))
            ?? Self.legacyIconVisibility(decoder) ?? iconVisibility
        iconMice = (try? values.decode(Set<String>.self, forKey: .iconMice)) ?? Self.legacyIconMice(decoder)
        // Earlier versions saved only names; `AppModel.updateMice` swaps in the ID once that mouse is seen.
        knownMice = (try? values.decode([KnownMouse].self, forKey: .knownMice))
            ?? (try? values.decode([String].self, forKey: .knownMice))?.map { KnownMouse(unitID: nil, name: $0) } ?? knownMice
        iconColor = try values.decodeIfPresent(IconColorMode.self, forKey: .iconColor) ?? iconColor
        chargingChangesColor = try values.decodeIfPresent(Bool.self, forKey: .chargingChangesColor)
            ?? Self.legacyChargingChangesColor(decoder) ?? chargingChangesColor
        pulsing = (try? values.decode(Set<BatteryLevel>.self, forKey: .pulsing)) ?? Self.legacyPulsing(decoder)
        colorsBolt = try values.decodeIfPresent(Bool.self, forKey: .colorsBolt) ?? colorsBolt
        batteryColors = try values.decodeIfPresent(BatteryColors.self, forKey: .batteryColors) ?? batteryColors
        if let saved = try values.decodeIfPresent(BatteryThresholds.self, forKey: .batteryThresholds),
           saved.critical >= BatteryThresholds.step, saved.critical < saved.low, saved.low <= 95 {
            batteryThresholds = saved
        }
        threshold = try values.decodeIfPresent(Double.self, forKey: .threshold) ?? threshold
        desktopMethod = try values.decodeIfPresent(DesktopMethod.self, forKey: .desktopMethod) ?? desktopMethod
        dpi = try values.decodeIfPresent(Int.self, forKey: .dpi)
        wheel = try values.decodeIfPresent(WheelMode.self, forKey: .wheel)
        thumbWheelReversed = try values.decodeIfPresent(Bool.self, forKey: .thumbWheelReversed)
        mappings = try values.decodeIfPresent([String: ButtonMapping].self, forKey: .mappings) ?? mappings
    }

    /// Earlier versions allowed a single mouse.
    private static func legacyIconMice(_ decoder: Decoder) -> Set<String> {
        enum Key: String, CodingKey { case iconMouse }
        let name = try? decoder.container(keyedBy: Key.self).decode(String.self, forKey: .iconMouse)
        return Set([name].compactMap { $0 })
    }

    /// Earlier versions could only show or hide the icon.
    private static func legacyIconVisibility(_ decoder: Decoder) -> IconVisibility? {
        enum Key: String, CodingKey { case showMenuBarIcon }
        let shown = try? decoder.container(keyedBy: Key.self).decode(Bool.self, forKey: .showMenuBarIcon)
        return shown.map { $0 ? .always : .never }
    }

    /// Earlier versions saved one mode for all colors, as "flash" and then "pulse".
    private static func legacyPulsing(_ decoder: Decoder) -> Set<BatteryLevel> {
        enum Key: String, CodingKey { case flash, pulse }
        guard let values = try? decoder.container(keyedBy: Key.self),
              let mode = (try? values.decode(String.self, forKey: .pulse)) ?? (try? values.decode(String.self, forKey: .flash))
        else { return [] }
        return mode == "low" ? [.low, .critical] : mode == "veryLow" ? [.critical] : []
    }

    /// Earlier versions saved a style: "color", "bolt" or "noChange".
    private static func legacyChargingChangesColor(_ decoder: Decoder) -> Bool? {
        enum Key: String, CodingKey { case chargingStyle }
        let style = try? decoder.container(keyedBy: Key.self).decode(String.self, forKey: .chargingStyle)
        return style.map { $0 != "bolt" && $0 != "noChange" }
    }

    public subscript(button: MouseButton) -> ButtonMapping {
        get { mappings[String(button.rawValue)] ?? .standard(for: button) }
        set { mappings[String(button.rawValue)] = newValue }
    }

    /// Buttons to take over; the value says whether movement is needed as well.
    var diversions: [MouseButton: Bool] {
        guard enabled else { return [:] }
        return MouseButton.allCases.reduce(into: [:]) { result, button in
            if self[button].customized { result[button] = self[button].hasSwipes }
        }
    }

    /// Whether the battery color thresholds have any effect.
    var showsBatteryColor: Bool { iconVisibility != .never && iconColor != .standard }

    func showsIcon(connected: Set<String>) -> Bool {
        switch iconVisibility {
        case .always: true
        case .anyMouse: !connected.isEmpty
        case .specificMouse: iconMice.isEmpty || !iconMice.isDisjoint(with: connected)
        case .never: false
        }
    }

    var mousePreferences: MousePreferences {
        MousePreferences(dpi: dpi, wheel: wheel, thumbWheelReversed: thumbWheelReversed)
    }

    /// Whether any action in use has to imitate the keyboard or mouse.
    var needsAccessibility: Bool {
        MouseButton.allCases.contains { button in
            self[button].customized && Gesture.allCases.contains { self[button][$0].needsAccessibility(desktopMethod) }
        }
    }

    private static let key = "config"

    static func load(from defaults: UserDefaults = .standard) -> Config {
        guard let data = defaults.data(forKey: key),
              let config = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return config
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
