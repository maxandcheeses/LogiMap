import AppKit
import Combine
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model = AppModel()
    private(set) var statusItem: NSStatusItem?
    private var iconObserver: AnyCancellable?
    private var motionObserver: AnyCancellable?
    private var appearanceObserver: AnyCancellable?
    /// Runs only while the icon is pulsing.
    private(set) var pulseTimer: Timer?
    private var window: NSWindow?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        observeMenuBarIcon()
        model.start()

        let launchedBefore = UserDefaults.standard.bool(forKey: "launchedBefore")
        UserDefaults.standard.set(true, forKey: "launchedBefore")
        if !launchedBefore {
            showSettings()
        } else {
            // Devices attach asynchronously, so give them a moment to report a missing permission.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                if model.needsPermissions { showSettings() }
            }
        }
    }

    func observeMenuBarIcon() {
        iconObserver = model.$config.combineLatest(model.$mouse, model.$connectedMice)
            .sink { [weak self] in self?.updateMenuBarIcon($0, $1, $2) }
        motionObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                updateMenuBarIcon(model.config, model.mouse, model.connectedMice)
            }
    }

    private func updateMenuBarIcon(_ config: Config, _ mouse: MouseInfo?, _ connected: Set<String>) {
        pulseTimer?.invalidate()
        pulseTimer = nil
        guard config.showsIcon(connected: connected) else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            appearanceObserver = nil
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            statusItem = item
            // The menu bar has its own look: the wallpaper can make it dark even in light mode.
            appearanceObserver = item.button?.publisher(for: \.effectiveAppearance)
                .map(Self.isDark).removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    updateMenuBarIcon(model.config, model.mouse, model.connectedMice)
                }
        }
        let dark = (statusItem?.button?.effectiveAppearance).map(Self.isDark) ?? false
        let image = MenuBarIcon.image(MenuBarIcon.look(config, mouse), config.batteryColors, colorsBolt: config.colorsBolt, dark: dark)
        statusItem?.button?.image = image
        statusItem?.button?.alphaValue = 1
        if MenuBarIcon.pulses(config, mouse, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) { pulse() }
        statusItem?.button?.appearsDisabled = !config.enabled
        let power = mouse?.powerWithoutLevel?.lowercased() ?? mouse?.batteryText.map { "battery \($0.lowercased())\(mouse?.powerSuffix ?? "")" }
        statusItem?.button?.toolTip = power.map { "LogiMap: \($0)" } ?? "LogiMap"
    }

    nonisolated static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// Fades the whole button: redrawing the image for each step costs dozens of times more CPU.
    private func pulse() {
        let opacities = MenuBarIcon.pulseOpacities
        var step = 0
        let timer = Timer(timeInterval: MenuBarIcon.pulseDuration / Double(opacities.count), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                step = (step + 1) % opacities.count
                self?.statusItem?.button?.alphaValue = opacities[step]
            }
        }
        RunLoop.main.add(timer, forMode: .common) // keeps going while the menu is open
        pulseTimer = timer
    }

    public func applicationWillTerminate(_ notification: Notification) { model.stop() }

    /// Opening the app again from Finder or Spotlight brings up settings.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings()
        return false
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        model.refreshMouse()

        // Titles are read by VoiceOver.
        add(MenuSwitch(model: model), title: "LogiMap", to: menu)
        menu.addItem(.separator())
        add(MenuDevice(model: model), title: model.statusTitle, to: menu)
        if model.needsPermissions { add("Allow Permissions…", #selector(showSettings), to: menu) }

        if let current = model.currentWheelMode, let standard = model.mouse?.wheel?.standard {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Scroll Wheel"))
            let isAutomatic = if case .automatic = current { true } else { false }
            for (title, mode, selected) in [
                ("Automatic", isAutomatic ? current : .automatic(standard), isAutomatic),
                ("Ratchet", .ratchet, current == .ratchet),
                ("Free Spin", .freeSpin, current == .freeSpin),
            ] {
                let item = add(title, #selector(chooseWheelMode), to: menu)
                item.representedObject = mode
                item.state = selected ? .on : .off
            }
        }
        menu.addItem(.separator())
        add("Settings…", #selector(showSettings), key: ",", to: menu)
        add("Quit LogiMap", #selector(quit), key: "q", to: menu)
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector?, key: String = "", to menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func add(_ content: some View, title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let view = NSHostingView(rootView: content)
        view.frame.size = view.fittingSize
        view.autoresizingMask = .width
        item.view = view
        menu.addItem(item)
    }

    @objc private func chooseWheelMode(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? WheelMode { model.config.wheel = mode }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showSettings() {
        if window == nil {
            let window = SettingsWindow(model: model)
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Drop the UI (and its polling timer) entirely while it isn't on screen.
    public func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}
