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
        monitor.preferences = config.mousePreferences
        monitor.start(config.diversions)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.monitor.refresh() }
        }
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
