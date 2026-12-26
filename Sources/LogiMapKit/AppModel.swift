import AppKit
import IOKit.hid
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    @Published var config: Config {
        didSet {
            guard config != oldValue else { return }
            config.save()
            if config.diversions != oldValue.diversions {
                router.cancel()
                monitor.apply(config.diversions)
            }
            if config.mousePreferences != oldValue.mousePreferences { monitor.apply(config.mousePreferences) }
        }
    }
    @Published var status = MouseMonitor.Status.searching
    @Published var canListen = false
    @Published var canControl = false
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginError: String?
    @Published private(set) var lastGesture: (button: MouseButton, gesture: Gesture)?

    /// Settings read from the mouse, while one is connected.
    @Published var mouse: MouseInfo?
    @Published var link: MouseMonitor.Link?
    /// IDs. A mouse stays in here for a moment after it's gone, so brief dropouts don't show.
    @Published private(set) var connectedMice: Set<String> = []
    var goneDelay: Duration = .seconds(5)
    private var goneTask: Task<Void, Never>?
    @Published private(set) var native = NativeMouseSettings.read()

    private let monitor = MouseMonitor()
    private var router = GestureRouter()

    init(config: Config = .load()) {
        self.config = config
        refreshPermissions()
    }

    func start() {
        monitor.onStatus = { [weak self] status in
            self?.status = status
            self?.updateListenNeed()
            if case .ready = status {} else { self?.router.cancel() }
        }
        monitor.onEvent = { [weak self] in self?.handle($0) }
        monitor.onInfo = { [weak self] info, link in
            if self?.mouse != info { self?.mouse = info }
            if self?.link != link { self?.link = link }
        }
        monitor.onMice = { [weak self] in self?.updateMice($0) }
        monitor.preferences = config.mousePreferences
        monitor.start(config.diversions)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.monitor.refresh() }
        }
    }

    func updateMice(_ mice: Set<KnownMouse>) {
        let current = Set(mice.map(\.id))
        goneTask?.cancel()
        goneTask = nil
        if !current.isSubset(of: connectedMice) { connectedMice.formUnion(current) }

        var new = config
        for mouse in mice.sorted(by: { $0.id < $1.id }) where !new.knownMice.contains(where: { $0.id == mouse.id }) {
            if let index = new.knownMice.firstIndex(where: { $0.id == mouse.name }) {
                // Known only by name until now.
                new.knownMice[index] = mouse
                if new.iconMice.remove(mouse.name) != nil { new.iconMice.insert(mouse.id) }
            } else {
                // "Specific mice" was chosen before any had been seen.
                if new.iconVisibility == .specificMouse, config.knownMice.isEmpty { new.iconMice.insert(mouse.id) }
                new.knownMice.append(mouse)
            }
        }
        if new != config { config = new }
        guard connectedMice != current else { return }
        goneTask = Task { [weak self, goneDelay] in
            try? await Task.sleep(for: goneDelay)
            if !Task.isCancelled { self?.connectedMice = current }
        }
    }

    /// Connected ones first. Mice of the same model get the end of their ID to tell them apart.
    var miceToChoose: [(id: String, label: String, connected: Bool)] {
        let mice = config.knownMice.map { mouse in
            let twins = config.knownMice.filter { $0.name == mouse.name }.count > 1
            return (id: mouse.id, label: twins && mouse.id != mouse.name ? "\(mouse.name) (\(mouse.id.suffix(4)))" : mouse.name,
                    connected: connectedMice.contains(mouse.id))
        }.sorted { $0.label < $1.label }
        return mice.filter(\.connected) + mice.filter { !$0.connected }
    }

    /// Only for a mouse that's away: a connected one would be found again at once.
    func forgetMouse(_ id: String) {
        guard !connectedMice.contains(id) else { return }
        var new = config
        new.knownMice.removeAll { $0.id == id }
        new.iconMice.remove(id)
        config = new
    }

    func stop() { monitor.restore() }
    func retry() { monitor.refresh() }
    func refreshMouse() { monitor.refreshInfo() }

    private func handle(_ event: ButtonSession.Event) {
        guard let (button, gesture) = router.handle(event, config: config, dpi: mouse?.dpi?.current ?? 1000) else { return }
        lastGesture = (button, gesture)
        config[button][gesture].perform(config.desktopMethod)
    }

    func setNative(_ new: NativeMouseSettings) {
        NativeMouseSettings.apply(new, replacing: native)
        native = new
    }

    /// Picks up changes made in System Settings.
    func refreshNative() {
        let current = NativeMouseSettings.read()
        if current != native { native = current }
    }

    func openMouseSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Mouse-Settings.extension")!)
    }

    // MARK: Permissions

    /// Input Monitoring only matters when macOS blocks the mouse without it; USB receivers don't need it.
    @Published private(set) var listenRequired = false
    var needsPermissions: Bool { listenRequired || controlRequired }
    var controlRequired: Bool { config.needsAccessibility && !canControl }

    private func updateListenNeed() {
        let required = monitor.needsInputMonitoring && !canListen
        if required != listenRequired { listenRequired = required }
    }

    func refreshPermissions() {
        let listen = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        let control = AXIsProcessTrusted()
        let gainedListen = listen && !canListen
        if listen != canListen { canListen = listen }
        if control != canControl { canControl = control }
        if gainedListen { monitor.refresh() }
        updateListenNeed()
        let login = SMAppService.mainApp.status == .enabled
        if login != launchAtLogin { launchAtLogin = login }
    }

    func requestListen() {
        if !IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) { openListenSettings() }
    }

    func requestControl() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if !AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) { openControlSettings() }
    }

    func openListenSettings() { openPrivacyPane("Privacy_ListenEvent") }
    func openControlSettings() { openPrivacyPane("Privacy_Accessibility") }

    private func openPrivacyPane(_ anchor: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        refreshPermissions()
    }
}
