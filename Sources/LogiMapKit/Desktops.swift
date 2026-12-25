import AppKit

/// Switches desktops and opens Mission Control without any privacy permission.
///
/// macOS moves to another desktop by itself when an app activates a window there, so this puts an
/// invisible window of our own on the target desktop and activates it, then passes focus to
/// whatever is frontmost there. Placing the window and reading the desktop list have no public
/// API, so those calls are looked up at run time and `isAvailable` is false if macOS drops them.
@MainActor
final class Desktops {
    static let shared = Desktops()

    enum Overview: String {
        case missionControl = "com.apple.expose.awake"
        case appExpose = "com.apple.expose.front.awake"
        case showDesktop = "com.apple.showdesktop.awake"
    }

    struct Desktop: Equatable {
        var id: UInt64
        /// Set for full-screen apps, which can't host our window.
        var fullScreenApp: pid_t?
    }

    private typealias Connection = @convention(c) () -> Int32
    private typealias CopyDisplays = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopySpaces = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias MoveWindows = @convention(c) (Int32, CFArray, CFArray) -> Void
    private typealias Notify = @convention(c) (CFString, Int32) -> Void

    private static func symbol<T>(_ name: String, in library: String, as type: T.Type) -> T? {
        guard let handle = dlopen(library, RTLD_LAZY), let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }
    private static let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let services = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"

    private let connection = symbol("CGSMainConnectionID", in: skyLight, as: Connection.self)
    private let copyDisplays = symbol("CGSCopyManagedDisplaySpaces", in: skyLight, as: CopyDisplays.self)
    private let copySpaces = symbol("CGSCopySpacesForWindows", in: skyLight, as: CopySpaces.self)
    private let addWindows = symbol("CGSAddWindowsToSpaces", in: skyLight, as: MoveWindows.self)
    private let removeWindows = symbol("CGSRemoveWindowsFromSpaces", in: skyLight, as: MoveWindows.self)
    private let notifyDock = symbol("CoreDockSendNotification", in: services, as: Notify.self)

    private var anchor: NSWindow?
    /// True until macOS registers the switch; it ignores another request before that.
    private var isSwitching = false
    /// Net desktops still to move once the current switch registers.
    private var queued = 0
    private var handOff: Task<Void, Never>?

    var isAvailable: Bool {
        connection != nil && copyDisplays != nil && copySpaces != nil && addWindows != nil && removeWindows != nil
    }

    func show(_ overview: Overview) { notifyDock?(overview.rawValue as CFString, 0) }

    /// Moves the display under the pointer by one desktop. Does nothing at either end.
    func move(by offset: Int) {
        if isSwitching {
            queued += offset
            return
        }
        guard isAvailable, let (desktops, current) = desktopsUnderPointer(),
              let target = Self.neighbour(of: current, by: offset, in: desktops) else { return }
        handOff?.cancel()
        let previousAnchor = anchor
        defer { previousAnchor?.orderOut(nil) }
        anchor = nil
        isSwitching = true
        handOff = Task { [weak self] in await self?.finish(at: target.id) }

        if let pid = target.fullScreenApp {
            NSApp.activate(ignoringOtherApps: true) // lets us pass activation on
            NSRunningApplication(processIdentifier: pid)?.activate()
            return
        }
        let window = AnchorWindow(at: NSEvent.mouseLocation)
        anchor = window
        window.orderBack(nil)
        place(window, on: target.id)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Waits for the switch to register, then passes focus on.
    private func finish(at space: UInt64) async {
        var arrived = false
        for attempt in 1...40 where !arrived {
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
            arrived = desktopsUnderPointer()?.current == space
            if !arrived, attempt % 12 == 0, let anchor {
                // macOS occasionally ignores an activation; ask again.
                NSApp.activate(ignoringOtherApps: true)
                anchor.makeKeyAndOrderFront(nil)
            }
        }
        isSwitching = false
        let next = arrived ? queued.signum() : 0
        queued = arrived ? queued - next : 0
        if next != 0 {
            move(by: next)
            if isSwitching { return }
            queued = 0 // reached the last desktop
        }
        guard arrived, anchor != nil else { return }
        // Windows of the new desktop take a moment to be listed as on screen.
        for _ in 0..<10 {
            if focusFrontmostApp(on: space) { return }
            try? await Task.sleep(for: .milliseconds(80))
            if Task.isCancelled { return }
        }
    }

    static func neighbour(of current: UInt64, by offset: Int, in desktops: [Desktop]) -> Desktop? {
        guard let index = desktops.firstIndex(where: { $0.id == current }),
              desktops.indices.contains(index + offset) else { return nil }
        return desktops[index + offset]
    }

    /// Parses one entry of CGSCopyManagedDisplaySpaces.
    static func parse(_ display: [String: Any]) -> (desktops: [Desktop], current: UInt64)? {
        func id(_ space: [String: Any]) -> UInt64? { (space["id64"] as? NSNumber)?.uint64Value }
        guard let spaces = display["Spaces"] as? [[String: Any]],
              let current = (display["Current Space"] as? [String: Any]).flatMap(id) else { return nil }
        let desktops = spaces.compactMap { space in
            id(space).map { Desktop(id: $0, fullScreenApp: (space["pid"] as? NSNumber)?.int32Value) }
        }
        return (desktops, current)
    }

    func desktopsUnderPointer() -> (desktops: [Desktop], current: UInt64)? {
        guard let connection, let copyDisplays,
              let displays = copyDisplays(connection())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        // One entry named "Main" when displays share desktops, otherwise one per display UUID.
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
        let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let uuid = number.flatMap { CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }
            .map { CFUUIDCreateString(nil, $0) as String }
        let display = displays.first { $0["Display Identifier"] as? String == uuid } ?? displays.first
        return display.flatMap(Self.parse)
    }

    private func spaces(of window: Int) -> [UInt64] {
        guard let connection, let copySpaces else { return [] }
        let found = copySpaces(connection(), 7, [window] as CFArray)?.takeRetainedValue() as? [NSNumber]
        return found?.map(\.uint64Value) ?? []
    }

    private func place(_ window: NSWindow, on space: UInt64) {
        guard let connection else { return }
        let old = spaces(of: window.windowNumber).filter { $0 != space }
        let windows = [window.windowNumber] as CFArray
        addWindows?(connection(), windows, [space] as CFArray)
        if !old.isEmpty { removeWindows?(connection(), windows, old as CFArray) }
    }

    /// Activating an app without a window here would make macOS jump away again, so only an app
    /// that has one gets focus. On an empty desktop we simply keep it.
    private func focusFrontmostApp(on space: UInt64) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let owner = windows.lazy.filter { $0[kCGWindowLayer as String] as? Int == 0 }.first { [self] in
            guard let number = $0[kCGWindowNumber as String] as? Int,
                  number != anchor?.windowNumber else { return false }
            return spaces(of: number).contains(space)
        }?[kCGWindowOwnerPID as String] as? pid_t
        guard let owner else { return false }
        if owner != getpid() { NSRunningApplication(processIdentifier: owner)?.activate() }
        anchor?.orderOut(nil)
        anchor = nil
        return true
    }
}

private final class AnchorWindow: NSPanel {
    init(at point: NSPoint) {
        super.init(contentRect: NSRect(origin: point, size: NSSize(width: 1, height: 1)),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        alphaValue = 0.01
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = .ignoresCycle
    }
    override var canBecomeKey: Bool { true }
}
