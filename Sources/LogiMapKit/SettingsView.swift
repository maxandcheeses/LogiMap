import Combine
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    enum Tab: String, CaseIterable {
        case buttons = "Buttons", mouse = "Mouse", general = "General", about = "About"

        var symbol: String {
            switch self {
            case .buttons: "hand.tap"
            case .mouse: "computermouse"
            case .general: "gearshape"
            case .about: "info.circle"
            }
        }
    }

    @ObservedObject var model: AppModel
    var tab = Tab.buttons
    @State var button = MouseButton.thumb
    @State private var customizingIcon = false
    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            if tab != .about {
                Section {
                    StatusRow(model: model)
                    if tab == .general || model.listenRequired { inputMonitoring }
                    if tab == .general || model.controlRequired { accessibility }
                }
            }
            switch tab {
            case .buttons: buttons
            case .mouse: MouseSettings(model: model)
            case .general: general
            case .about: AboutPage(model: model)
            }
        }
        .formStyle(.grouped)
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
        .sheet(isPresented: $customizingIcon) { IconSettings(model: model) }
        .onReceive(poll) { _ in
            model.refreshPermissions()
            model.refreshNative()
        }
    }

    private var inputMonitoring: some View {
        PermissionRow(title: "Input Monitoring", reason: model.canListen || model.listenRequired
                        ? "Lets LogiMap read your mouse buttons."
                        : "Only needed for mice connected over Bluetooth.",
                      granted: model.canListen, required: model.listenRequired, request: model.requestListen,
                      openSettings: model.openListenSettings)
    }

    private var accessibility: some View {
        PermissionRow(title: "Accessibility", reason: model.controlRequired || model.canControl
                        ? "Lets LogiMap press keys and click for you."
                        : "Only needed for actions that press keys or click for you.",
                      granted: model.canControl, required: model.controlRequired, request: model.requestControl,
                      openSettings: model.openControlSettings)
    }

    @ViewBuilder private var buttons: some View {
        Section {
            Picker("Button", selection: $button) {
                ForEach(MouseButton.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Toggle(isOn: $model.config[button].customized) {
                Text("Customize this button")
                Text(button.location)
            }
            if let limit { Text(limit).font(.caption).foregroundStyle(.orange) }
            ForEach(Gesture.allCases) { gesture in
                ActionRow(gesture: gesture, action: $model.config[button][gesture],
                          justFired: model.lastGesture.map { $0 == (button, gesture) } ?? false,
                          problem: model.config[button].customized
                            ? model.config[button][gesture].problem(model.config.desktopMethod, accessibility: model.canControl) : nil)
            }
            .disabled(!model.config[button].customized)
        }
        Section {
            LabeledContent("Swipe distance") {
                Slider(value: $model.config.threshold, in: 30...300) { EmptyView() }
                    minimumValueLabel: { Text("Short") } maximumValueLabel: { Text("Long") }
                    .frame(width: 260)
            }
        }
    }

    @ViewBuilder private var general: some View {
        Section {
            Picker(selection: $model.config.desktopMethod) {
                ForEach(DesktopMethod.allCases) { Text($0.title).tag($0) }
            } label: {
                Text("Switch desktops using")
                Text("Also applies to Mission Control, App Exposé and Show Desktop.")
            }
        }
        Section {
            Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: model.setLaunchAtLogin))
            if let error = model.loginError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            Picker(selection: iconVisibility) {
                ForEach(IconVisibility.allCases) { Text($0.title).tag($0) }
            } label: {
                Text("Show menu bar icon")
                if model.config.iconVisibility != .always {
                    Text("While it’s hidden, open LogiMap again to get back to these settings.")
                }
            }
            if model.config.iconVisibility == .specificMouse {
                if model.config.knownMice.isEmpty {
                    Text("No mouse found yet. Move yours to wake it, and it will appear here.").foregroundStyle(.secondary)
                } else {
                    ForEach(model.miceToChoose, id: \.id) { id, label, connected in
                        LabeledContent {
                            HStack(spacing: 12) {
                                if !connected {
                                    Button { model.forgetMouse(id) } label: { Image(systemName: "minus.circle") }
                                        .buttonStyle(.borderless)
                                        .help("Forget this mouse. It comes back if you connect it again.")
                                        .accessibilityLabel("Forget \(label)")
                                }
                                Toggle(label, isOn: Binding { model.config.iconMice.contains(id) } set: {
                                    if $0 { model.config.iconMice.insert(id) } else { model.config.iconMice.remove(id) }
                                })
                                .labelsHidden()
                                .toggleStyle(.switch)
                            }
                        } label: {
                            Text(label)
                            if connected {
                                Text("\(Text(Image(systemName: "circle.fill")).font(.system(size: 7)).baselineOffset(1.5).foregroundStyle(.green)) Connected now")
                                    .accessibilityLabel("Connected now")
                            } else {
                                Text("Not connected")
                            }
                        }
                    }
                    if model.config.iconMice.isEmpty {
                        Text("Turn on at least one mouse. Until then, the icon always shows.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if model.config.iconVisibility != .never {
                LabeledContent {
                    Button("Customize…") { customizingIcon = true }
                } label: {
                    Text("Menu bar icon")
                    Text("Battery colors, charging and pulsing.")
                }
            }
            HStack {
                Spacer()
                Button("Quit LogiMap") { NSApp.terminate(nil) }
            }
        }
    }

    /// Starts with the connected mouse, so choosing "specific" doesn't hide the icon by surprise.
    private var iconVisibility: Binding<IconVisibility> {
        Binding { model.config.iconVisibility } set: {
            var config = model.config
            config.iconVisibility = $0
            if $0 == .specificMouse, config.iconMice.isEmpty {
                config.iconMice = model.connectedMice.isEmpty ? Set(config.knownMice.map(\.id)) : model.connectedMice
            }
            model.config = config
        }
    }

    private var limit: String? {
        guard case .ready(_, let limits) = model.status else { return nil }
        switch limits[button] {
        case .unavailable: return "This mouse doesn’t allow remapping this button."
        case .clickOnly: return "This mouse only supports clicks on this button, not hold + move."
        case nil: return nil
        }
    }
}

struct AboutPage: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
                    .accessibilityHidden(true)
                Text("LogiMap").font(.title.bold())
                Text("Made by Maxwell Luong")
                Text("Remap your Logitech mouse’s buttons, swipe between desktops with the thumb button, and adjust how the mouse feels.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)
                Button { NSWorkspace.shared.open(Self.coffee) } label: {
                    Label("Buy Me a Coffee", systemImage: "cup.and.saucer.fill")
                }
                .controlSize(.large)
                .help(Self.coffee.absoluteString)
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        Section {
            LabeledContent("Version", value: Self.version)
            LabeledContent("macOS", value: Self.system)
            if case .ready = model.status { LabeledContent("Mouse", value: model.statusTitle) }
        } footer: {
            Text("LogiMap is an independent app. It isn’t made or endorsed by Logitech.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
        .textSelection(.enabled)
    }

    static let coffee = URL(string: "https://buymeacoffee.com/maxwellluong")!

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }
    private static var system: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)" + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
    }
}

/// The Customize popup for the menu bar icon.
struct IconSettings: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text("Menu Bar Icon").font(.headline).padding(.top, 16)
            Form {
                Section {
                    Picker("Icon color", selection: $model.config.iconColor) {
                        ForEach(IconColorMode.allCases) { Text($0.title).tag($0) }
                    }
                    if model.config.showsBatteryColor {
                        if model.config.iconColor == .always { colorRow("Good battery", .good) }
                        let thresholds = model.config.batteryThresholds
                        if model.mouse?.batteryIsCoarse == true {
                            colorRow("Low battery", .low) {
                                readings("Low battery", $model.config.batteryThresholds.lowReading, thresholds.lowReadings)
                            }
                            colorRow("Very low battery", .critical) {
                                readings("Very low battery", $model.config.batteryThresholds.criticalReading, thresholds.criticalReadings)
                            }
                        } else {
                            colorRow("Low battery, below", .low) {
                                percentage("Low battery", $model.config.batteryThresholds.low, thresholds.lowRange)
                            }
                            colorRow("Very low battery, below", .critical) {
                                percentage("Very low battery", $model.config.batteryThresholds.critical, thresholds.criticalRange)
                            }
                        }
                    }
                }
                Section {
                    Toggle(isOn: $model.config.chargingChangesColor) {
                        Text("Change color while plugged in")
                        Text("The icon always shows a bolt while plugged in.")
                    }
                    if model.config.chargingChangesColor {
                        colorRow("Charging", .charging)
                        colorRow("Fully charged", .charged)
                    }
                    // Without any color the icon is plain, and so is its bolt.
                    if model.config.chargingChangesColor || model.config.showsBatteryColor {
                        Toggle(isOn: $model.config.colorsBolt) {
                            Text("Color the bolt")
                            Text("Otherwise it's grey, to suit the menu bar.")
                        }
                        if model.config.colorsBolt {
                            ColorPicker("Bolt", selection: Binding {
                                Color(nsColor: model.config.batteryColors.bolt)
                            } set: {
                                model.config.batteryColors.bolt = NSColor($0)
                            }, supportsOpacity: false)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if model.config.batteryColors.isCustomized {
                    Button("Reset Colors") { model.config.batteryColors = BatteryColors() }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 470)
        .fixedSize(horizontal: false, vertical: true)
        // The system color panel is a separate window that would otherwise stay behind.
        .onDisappear { if NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() } }
    }

    /// For mice that report exact percentages.
    private func percentage(_ title: String, _ threshold: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        Stepper(value: threshold, in: range, step: BatteryThresholds.step) {
            Text("\(threshold.wrappedValue)%").monospacedDigit()
        }
        .accessibilityLabel("\(title) percentage")
    }

    /// For mice that only report a few percentages.
    private func readings(_ title: String, _ reading: Binding<Int>, _ choices: [Int]) -> some View {
        Picker("\(title) percentage", selection: reading) {
            ForEach(choices, id: \.self) { Text($0 == 0 ? "Never" : "\($0)% or less").tag($0) }
        }
        .labelsHidden()
        .fixedSize()
    }

    /// A pulse switch and color picker, plus a control for when the color starts if that can be changed.
    private func colorRow(_ title: String, _ level: BatteryLevel, @ViewBuilder start: () -> some View = { EmptyView() }) -> some View {
        LabeledContent(title) {
            HStack(spacing: 12) {
                start()
                Toggle("Pulse", isOn: Binding {
                    model.config.pulsing.contains(level)
                } set: {
                    if $0 { model.config.pulsing.insert(level) } else { model.config.pulsing.remove(level) }
                })
                .toggleStyle(.checkbox)
                .accessibilityLabel("Pulse, \(title)")
                ColorPicker("\(title) color", selection: Binding {
                    Color(nsColor: model.config.batteryColors[level])
                } set: {
                    model.config.batteryColors[level] = NSColor($0)
                }, supportsOpacity: false)
                .labelsHidden()
            }
        }
    }
}

private struct MouseSettings: View {
    @ObservedObject var model: AppModel
    /// Value under the thumb while dragging; sent to the mouse on release.
    @State private var draggedDPI: Double?
    @State private var draggedThreshold: Double?

    var body: some View {
        Section {
            if let dpi = model.mouse?.dpi {
                LabeledContent {
                    HStack {
                        Slider(value: Binding { draggedDPI ?? Double(dpi.current) } set: { draggedDPI = $0 },
                               in: Double(dpi.range.lowerBound)...Double(dpi.range.upperBound)) { EmptyView() }
                            onEditingChanged: { editing in
                                guard !editing, let value = draggedDPI else { return }
                                model.config.dpi = Int((value / Double(dpi.step)).rounded()) * dpi.step
                                draggedDPI = nil
                            }
                            .frame(width: 180)
                        Text("\(Int(((draggedDPI ?? Double(dpi.current)) / Double(dpi.step)).rounded()) * dpi.step) DPI")
                            .monospacedDigit().frame(width: 70, alignment: .trailing)
                        Button("Reset") { model.config.dpi = nil }.disabled(model.config.dpi == nil)
                    }
                } label: {
                    Text("Sensitivity")
                }
            }
            if let wheel = model.mouse?.wheel { wheelRows(wheel) }
            if let reversed = model.mouse?.thumbWheelReversed {
                Toggle(isOn: Binding { model.config.thumbWheelReversed ?? reversed } set: { model.config.thumbWheelReversed = $0 }) {
                    Text("Reverse thumb wheel")
                    Text("Swaps left and right when scrolling sideways.")
                }
            }
            if let link = model.link { LabeledContent("Connection", value: link.title) }
            if let battery = model.mouse?.batteryText {
                LabeledContent("Battery", value: "\(battery)\(model.mouse?.powerSuffix ?? "")")
            }
            if let status = model.mouse?.powerWithoutLevel {
                LabeledContent("Battery", value: status)
            }
            if model.mouse == nil {
                Text("Connect the mouse to see its settings and battery.").foregroundStyle(.secondary)
            }
        } header: {
            Text("This mouse")
        }
        .onAppear(perform: model.refreshMouse)
        Section {
            StopSlider(title: "Tracking speed", stops: NativeMouseSettings.trackingStops, value: native(\.tracking))
            StopSlider(title: "Scrolling speed", stops: NativeMouseSettings.scrollingStops, value: native(\.scrolling))
            StopSlider(title: "Double-click speed", detail: "Apps that are already open may need reopening.",
                       stops: NativeMouseSettings.doubleClickStops, value: native(\.doubleClick))
            Toggle(isOn: native(\.naturalScrolling)) {
                Text("Natural scrolling")
                Text("Also affects the trackpad.")
            }
            HStack {
                Text("Pointer acceleration can only be changed in System Settings.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Mouse Settings…", action: model.openMouseSettings)
            }
        } header: {
            Text("macOS settings for all mice")
        }
    }

    private enum WheelChoice: String, CaseIterable {
        case automatic = "Automatic", ratchet = "Ratchet", freeSpin = "Free spin"

        var detail: String {
            switch self {
            case .automatic: "Clicks as it turns, and spins freely when flicked."
            case .ratchet: "Always clicks as it turns."
            case .freeSpin: "Always spins freely."
            }
        }
    }

    @ViewBuilder private func wheelRows(_ wheel: MouseInfo.Wheel) -> some View {
        let mode = model.config.wheel ?? wheel.mode
        let choice: WheelChoice = switch mode {
        case .automatic: .automatic
        case .ratchet: .ratchet
        case .freeSpin: .freeSpin
        }
        Picker(selection: Binding { choice } set: {
            model.config.wheel = switch $0 {
            case .automatic: .automatic(wheel.standard)
            case .ratchet: .ratchet
            case .freeSpin: .freeSpin
            }
        }) {
            ForEach(WheelChoice.allCases, id: \.self) { Text($0.rawValue) }
        } label: {
            Text("Scroll wheel")
            Text(choice.detail)
        }
        .pickerStyle(.segmented)
        if case .automatic(let threshold) = mode {
            LabeledContent("Flick needed to spin freely") {
                Slider(value: Binding { draggedThreshold ?? Double(threshold) } set: { draggedThreshold = $0 }, in: 1...49) { EmptyView() }
                    minimumValueLabel: { Text("Light") } maximumValueLabel: { Text("Hard") }
                    onEditingChanged: { editing in
                        guard !editing, let value = draggedThreshold else { return }
                        model.config.wheel = .automatic(Int(value.rounded()))
                        draggedThreshold = nil
                    }
                    .frame(width: 260)
            }
        }
    }

    private func native<T>(_ path: WritableKeyPath<NativeMouseSettings, T>) -> Binding<T> {
        Binding { model.native[keyPath: path] } set: {
            var new = model.native
            new[keyPath: path] = $0
            model.setNative(new)
        }
    }
}

/// A slider over the uneven steps macOS uses.
private struct StopSlider: View {
    let title: String
    var detail: String?
    let stops: [Double]
    @Binding var value: Double

    var body: some View {
        LabeledContent {
            Slider(value: Binding {
                Double(stops.indices.min { abs(stops[$0] - value) < abs(stops[$1] - value) } ?? 0)
            } set: { value = stops[Int($0.rounded())] }, in: 0...Double(stops.count - 1), step: 1) { EmptyView() }
                minimumValueLabel: { Text("Slow") } maximumValueLabel: { Text("Fast") }
                .frame(width: 260)
        } label: {
            Text(title)
            if let detail { Text(detail) }
        }
    }
}

private struct StatusRow: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(model.statusColor).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.statusTitle)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if case .failed = model.status { Button("Retry", action: model.retry) }
            Toggle("Enabled", isOn: $model.config.enabled).labelsHidden().toggleStyle(.switch)
        }
    }

    private var detail: String {
        switch model.status {
        case .searching: "Connect your MX Master with its USB receiver or Bluetooth."
        case .waiting: "Move it to wake it. If that doesn’t help, press its Easy-Switch button to select this Mac."
        case .connecting: "Connecting…"
        case .ready: model.config.enabled ? "Connected\(model.link.map { " by \($0.title)" } ?? "")" : "Paused. All buttons have their normal behaviour."
        case .failed(_, let reason): reason
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let reason: String
    let granted: Bool
    let required: Bool
    let request: () -> Void
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : required ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(granted ? .green : required ? .orange : .secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(granted || !required ? title : "\(title) permission needed")
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("Allowed").foregroundStyle(.secondary)
                Button("Open Settings…", action: openSettings)
                    .help("Show \(title) in System Settings")
            } else if required {
                Button("Allow…", action: request)
            } else {
                Text("Not needed").foregroundStyle(.secondary)
            }
        }
    }
}

private struct ActionRow: View {
    let gesture: Gesture
    @Binding var action: Action
    let justFired: Bool
    let problem: String?

    private enum Choice: Hashable { case none, system(SystemAction), shortcut, app }

    private var choice: Binding<Choice> {
        Binding {
            switch action {
            case .none: .none
            case .system(let action): .system(action)
            case .shortcut: .shortcut
            case .openApp: .app
            }
        } set: {
            switch $0 {
            case .none: action = .none
            case .system(let new): action = .system(new)
            case .shortcut: action = .shortcut(nil)
            case .app: action = .openApp(nil)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(gesture.title, systemImage: gesture.symbol)
                    .foregroundStyle(justFired ? Color.accentColor : .primary)
                Spacer()
                extra
                Picker(gesture.title, selection: choice) {
                    Text("Do nothing").tag(Choice.none)
                    items(SystemAction.windows)
                    items(SystemAction.volume)
                    Divider()
                    Text("Open app").tag(Choice.app)
                    Section("Needs Accessibility permission") {
                        ForEach(SystemAction.simulatingInput) { Text($0.title).tag(Choice.system($0)) }
                        Text("Keyboard shortcut").tag(Choice.shortcut)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private func items(_ actions: [SystemAction]) -> some View {
        Divider()
        ForEach(actions) { Text($0.title).tag(Choice.system($0)) }
    }

    @ViewBuilder private var extra: some View {
        switch action {
        case .shortcut(let combo):
            ShortcutRecorder(combo: Binding { combo } set: { action = .shortcut($0) })
        case .openApp(let path):
            Button(path.map { FileManager.default.displayName(atPath: $0) } ?? "Choose…", action: chooseApp)
        default:
            EmptyView()
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url { action = .openApp(url.path) }
    }
}
