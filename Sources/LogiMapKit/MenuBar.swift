import AppKit
import SwiftUI

/// How the menu bar icon uses color.
public enum IconColorMode: String, Codable, CaseIterable, Identifiable {
    case standard, whenLow, always

    public var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: "Standard"
        case .whenLow: "Battery color when low"
        case .always: "Always battery color"
        }
    }

    /// The level to color the icon by; nil keeps the normal menu bar look.
    func level(battery: Int?, thresholds: BatteryThresholds) -> BatteryLevel? {
        guard let battery else { return nil }
        let level = BatteryLevel(battery, thresholds)
        switch self {
        case .standard: return nil
        case .whenLow: return level == .good ? nil : level
        case .always: return level
        }
    }
}

/// Battery percentages below which the color changes. Critical always starts below low.
public struct BatteryThresholds: Codable, Equatable {
    public static let step = 5
    public var low = 40
    public var critical = 15

    var lowRange: ClosedRange<Int> { critical + Self.step...95 }
    var criticalRange: ClosedRange<Int> { Self.step...low - Self.step }

    // For mice that only report 100, 50, 20 and 5%: the highest reading that gets the color. 0 is never.
    private static func reading(below threshold: Int) -> Int { [50, 20, 5].first { $0 < threshold } ?? 0 }

    var lowReading: Int {
        get { Self.reading(below: low) }
        set {
            low = newValue + Self.step
            if criticalReading >= newValue { criticalReading = Self.reading(below: newValue) }
        }
    }
    var criticalReading: Int {
        get { Self.reading(below: critical) }
        set { critical = newValue + Self.step }
    }
    /// The useful choices, plus whatever an earlier setting amounts to.
    var lowReadings: [Int] { Set([50, 20, lowReading]).sorted(by: >) }
    var criticalReadings: [Int] { Set([20, 5].filter { $0 < lowReading } + [criticalReading]).sorted(by: >) }
}

/// Colors chosen by the user as 0xRRGGBB; a missing one uses the macOS system color.
public struct BatteryColors: Codable, Equatable {
    private var custom: [String: Int] = [:]
    var isCustomized: Bool { !custom.isEmpty }

    subscript(level: BatteryLevel) -> NSColor {
        get { self[level.rawValue, default: level.standardColor] }
        set { self[level.rawValue, default: level.standardColor] = newValue }
    }

    /// Dark grey, or light grey on a dark menu bar.
    static func plainBolt(dark: Bool) -> NSColor {
        let white: CGFloat = dark ? 0.8 : 1 / 3
        return NSColor(srgbRed: white, green: white, blue: white, alpha: 1)
    }
    /// The charging bolt, if the user wants it in color.
    var bolt: NSColor {
        get { self["bolt", default: .systemGreen] }
        set { self["bolt", default: .systemGreen] = newValue }
    }

    private subscript(name: String, default standard: NSColor) -> NSColor {
        get {
            guard let hex = custom[name] else { return standard }
            func part(_ shift: Int) -> CGFloat { CGFloat(hex >> shift & 0xFF) / 255 }
            return NSColor(srgbRed: part(16), green: part(8), blue: part(0), alpha: 1)
        }
        set {
            guard let rgb = newValue.usingColorSpace(.sRGB) else { return }
            func part(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
            custom[name] = part(rgb.redComponent) << 16 | part(rgb.greenComponent) << 8 | part(rgb.blueComponent)
        }
    }
}

/// What a battery color stands for.
enum BatteryLevel: String, CaseIterable, Codable {
    case good, low, critical, charging, charged

    /// The plugged-in state, or nil when running on battery.
    static func pluggedIn(_ mouse: MouseInfo?) -> BatteryLevel? {
        guard let mouse, mouse.charging else { return nil }
        return mouse.fullyCharged ? .charged : .charging
    }

    init(_ percent: Int, _ thresholds: BatteryThresholds) {
        self = percent < thresholds.critical ? .critical : percent < thresholds.low ? .low : .good
    }
    var standardColor: NSColor {
        switch self {
        case .good, .charged: .systemGreen
        case .low: .systemYellow
        case .critical: .systemRed
        case .charging: .systemBlue
        }
    }
}

@MainActor
enum MenuBarIcon {
    struct Look: Equatable {
        var level: BatteryLevel?
        var bolt = false
    }

    static func look(_ config: Config, _ mouse: MouseInfo?) -> Look {
        let charging = mouse?.charging ?? false
        if config.chargingChangesColor, let level = BatteryLevel.pluggedIn(mouse) { return Look(level: level, bolt: true) }
        return Look(level: config.iconColor.level(battery: mouse?.battery, thresholds: config.batteryThresholds),
                    bolt: charging)
    }

    static func pulses(_ config: Config, _ mouse: MouseInfo?, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, let level = look(config, mouse).level, config.pulsing.contains(level) else { return false }
        // A low battery stops being urgent once the mouse is plugged in.
        return mouse?.charging != true || level == .charging || level == .charged
    }

    static let pulseDuration = 4.5
    /// Opacity through one pulse, easing from full to slightly dimmed and back.
    static let pulseOpacities: [CGFloat] = (0..<68).map { 0.775 + 0.225 * cos(2 * .pi * CGFloat($0) / 68) }

    static func image(_ look: Look, _ colors: BatteryColors, colorsBolt: Bool = false, dark: Bool = false) -> NSImage? {
        let color = look.level.map { resolved(colors[$0], dark: dark) }
        let boltColor = colorsBolt ? resolved(colors.bolt, dark: dark) : BatteryColors.plainBolt(dark: dark)
        guard let mouse = symbol("computermouse.fill", color) else { return nil }
        let bolt = look.bolt ? NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(boltShape(color == nil ? nil : boltColor)) : nil
        // The same canvas with or without the bolt, so the mouse never moves in the menu bar.
        let overhang: CGFloat = 4
        let size = NSSize(width: mouse.size.width + 2 * overhang, height: mouse.size.height)
        let image = NSImage(size: size, flipped: false) { _ in
            mouse.draw(in: NSRect(origin: NSPoint(x: overhang, y: 0), size: mouse.size))
            guard let bolt else { return true }
            // A badge over the bottom right corner, with a gap cut around it so it reads in any color.
            let badge = NSRect(origin: NSPoint(x: size.width - bolt.size.width, y: 0), size: bolt.size)
            for angle in stride(from: 0, to: 2 * CGFloat.pi, by: .pi / 8) {
                bolt.draw(in: badge.offsetBy(dx: cos(angle) * 1.2, dy: sin(angle) * 1.2),
                          from: .zero, operation: .destinationOut, fraction: 1)
            }
            bolt.draw(in: badge)
            return true
        }
        image.isTemplate = color == nil
        image.accessibilityDescription = look.bolt ? "LogiMap, mouse charging" : "LogiMap"
        return image
    }

    /// System colors have a light and a dark version; this picks the one for the menu bar.
    private static func resolved(_ color: NSColor, dark: Bool) -> NSColor {
        var result = color
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.sRGB) ?? color
        }
        return result
    }

    private static func boltShape(_ color: NSColor?) -> NSImage.SymbolConfiguration {
        let shape = NSImage.SymbolConfiguration(pointSize: 8, weight: .black)
        return color.map { shape.applying(.init(paletteColors: [$0])) } ?? shape
    }

    private static func symbol(_ name: String, _ color: NSColor?) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "LogiMap")
        guard let color else {
            image?.isTemplate = true // follows the menu bar's own light and dark look
            return image
        }
        let colored = image?.withSymbolConfiguration(.init(paletteColors: [color]))
        colored?.isTemplate = false
        return colored
    }
}

/// First row of the menu, like the one in the system's own Bluetooth and Wi-Fi menus.
struct MenuSwitch: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack {
            Text("LogiMap").font(.system(size: 13, weight: .semibold))
            Spacer()
            Toggle("LogiMap", isOn: $model.config.enabled)
                .toggleStyle(MenuSwitchStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .frame(minWidth: 270)
    }
}

/// macOS greys out its own switch in inactive windows, which menus always are, so on and off would look alike.
/// This has the same size and shape, and keeps the accent color.
private struct MenuSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { configuration.isOn.toggle() }
        } label: {
            Capsule()
                .fill(configuration.isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                .frame(width: 44, height: 20)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule().fill(.white).shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                        .frame(width: 26, height: 16).padding(2)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// The mouse, how it's connected, and its battery.
struct MenuDevice: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "computermouse.fill")
                .font(.system(size: 13))
                .foregroundStyle(isActive ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .frame(width: 26, height: 26)
                .background(isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.statusTitle).font(.system(size: 13)).lineLimit(1)
                Text(model.menuDetail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let status = model.mouse?.powerWithoutLevel {
                Label(status, systemImage: "bolt.fill").font(.system(size: 11)).foregroundStyle(.secondary)
            } else if let battery = model.mouse?.battery {
                HStack(spacing: 4) {
                    Text(model.mouse?.batteryText ?? "").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: symbol(battery)).foregroundStyle(.secondary, Color(nsColor: gaugeColor(battery)))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Battery \(model.mouse?.batteryText ?? "")\(model.mouse?.powerSuffix ?? "")")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .frame(minWidth: 270)
    }

    private var isActive: Bool {
        if case .ready = model.status { model.config.enabled } else { false }
    }

    private func gaugeColor(_ battery: Int) -> NSColor {
        let pluggedIn = model.config.chargingChangesColor ? BatteryLevel.pluggedIn(model.mouse) : nil
        return model.config.batteryColors[pluggedIn ?? BatteryLevel(battery, model.config.batteryThresholds)]
    }

    private func symbol(_ battery: Int) -> String {
        if model.mouse?.charging == true { return "battery.100percent.bolt" }
        return switch battery {
        case 88...: "battery.100percent"
        case 63..<88: "battery.75percent"
        case 38..<63: "battery.50percent"
        case 13..<38: "battery.25percent"
        default: "battery.0percent"
        }
    }
}

extension MouseInfo {
    var batteryText: String? { battery.map { "\($0)%" } }
    /// The MX Master 3 reports no percentage on the cable, so this stands in for it.
    var powerWithoutLevel: String? {
        guard charging, battery == nil else { return nil }
        return fullyCharged ? "Fully charged" : "Charging"
    }
    var powerSuffix: String { fullyCharged ? ", fully charged" : charging ? ", charging" : "" }
}

extension AppModel {
    var statusTitle: String {
        switch status {
        case .searching: "No mouse connected"
        case .waiting: "Waiting for the mouse"
        case .connecting(let name), .ready(let name, _), .failed(let name, _):
            // Receivers report "Wireless Mouse MX Master 3".
            name.hasPrefix("Wireless Mouse ") ? String(name.dropFirst("Wireless Mouse ".count)) : name
        }
    }

    var statusColor: Color {
        switch status {
        case .ready: config.enabled ? .green : .secondary
        case .failed: .orange
        default: .secondary
        }
    }

    /// One short line; the settings window has room for the full explanation.
    var menuDetail: String {
        switch status {
        case .searching: "Connect by USB receiver or Bluetooth"
        case .waiting: "Move it to wake it"
        case .connecting: "Connecting…"
        case .ready: config.enabled ? link?.shortTitle ?? "Connected" : "Paused"
        case .failed: "Needs attention"
        }
    }

    var currentWheelMode: WheelMode? { mouse?.wheel.map { config.wheel ?? $0.mode } }
}
