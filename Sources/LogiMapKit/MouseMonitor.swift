import Foundation
import IOKit.hid

/// Finds Logitech mice, on Bluetooth or behind a USB receiver, through IOKit.
@MainActor
final class MouseMonitor {
    enum Status: Equatable {
        case searching
        /// A receiver is plugged in, but its mouse is asleep or on another computer.
        case waiting
        case connecting(String)
        case ready(String, [MouseButton: ButtonSession.Limit])
        case failed(String, String)

        fileprivate var priority: Int {
            switch self {
            case .ready: 4
            case .connecting: 3
            case .failed: 2
            case .waiting: 1
            case .searching: 0
            }
        }
    }

    /// How the active mouse reaches this Mac.
    enum Link: Equatable {
        case bluetooth, unifying, bolt, receiver

        init(product: Int, isReceiver: Bool) {
            self = switch product {
            case _ where !isReceiver: .bluetooth
            case 0xC52B, 0xC532: .unifying
            case 0xC548: .bolt
            default: .receiver
            }
        }
        var title: String {
            switch self {
            case .bluetooth: "Bluetooth"
            case .unifying: "USB receiver (Logitech Unifying)"
            case .bolt: "USB receiver (Logi Bolt)"
            case .receiver: "USB receiver"
            }
        }
        var shortTitle: String { self == .bluetooth ? "Bluetooth" : "USB receiver" }
    }

    var onStatus: ((Status) -> Void)?
    var onEvent: ((ButtonSession.Event) -> Void)?
    var onInfo: ((MouseInfo?, Link?) -> Void)?
    /// All mice in working order; the status only covers one.
    var onMice: ((Set<KnownMouse>) -> Void)?
    var preferences = MousePreferences()
    /// True when a mouse is present but macOS refuses access without Input Monitoring.
    private(set) var needsInputMonitoring = false

    private static let logitech = 0x046D
    private static let bluetoothUsagePage = 0xFF43
    private static let receiverUsagePage = 0xFF00
    private static let receiverProducts = 0xC500...0xC5FF

    private final class Connection {
        let hub: HIDPPHub
        let link: Link
        let buffer: UnsafeMutablePointer<UInt8>

        init(hub: HIDPPHub, link: Link, bufferSize: Int) {
            self.hub = hub
            self.link = link
            buffer = .allocate(capacity: bufferSize)
        }
        deinit { buffer.deallocate() }
    }

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var connections: [IOHIDDevice: Connection] = [:]
    /// Devices that are present but could not be opened, with the reason.
    private var blocked: [IOHIDDevice: Status] = [:]
    private var buttons: [MouseButton: Bool] = [:]

    func start(_ buttons: [MouseButton: Bool]) {
        self.buttons = buttons
        IOHIDManagerSetDeviceMatchingMultiple(manager, [Self.bluetoothUsagePage, Self.receiverUsagePage].map {
            [kIOHIDVendorIDKey: Self.logitech, kIOHIDDeviceUsagePageKey: $0]
        } as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            let monitor = Unmanaged<MouseMonitor>.fromOpaque(context!).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.attach(device) }
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            let monitor = Unmanaged<MouseMonitor>.fromOpaque(context!).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.detach(device) }
        }, context)
        // Common modes keep gestures working while a menu is open.
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        publishStatus()
    }

    func apply(_ buttons: [MouseButton: Bool]) {
        self.buttons = buttons
        connections.values.forEach { $0.hub.configure(buttons) }
    }

    /// Re-opens blocked devices and re-applies settings; used after wake or a permission change.
    func refresh() {
        let waiting = blocked.keys
        blocked.removeAll()
        waiting.forEach(attach)
        apply(buttons)
    }

    func apply(_ preferences: MousePreferences) {
        self.preferences = preferences
        connections.values.flatMap(\.hub.sessions).forEach { $0.apply(preferences) }
    }

    func refreshInfo() { connections.values.flatMap(\.hub.sessions).forEach { $0.refreshInfo() } }

    func restore() { connections.values.forEach { $0.hub.restore() } }

    private func attach(_ device: IOHIDDevice) {
        guard connections[device] == nil else { return }
        func property<T>(_ key: String) -> T? { IOHIDDeviceGetProperty(device, key as CFString) as? T }

        let product = property(kIOHIDProductIDKey) ?? 0
        let onBluetooth = IOHIDDeviceConformsTo(device, UInt32(Self.bluetoothUsagePage), 0x0202)
        let isReceiver = Self.receiverProducts.contains(product)
        guard onBluetooth || isReceiver else { return }
        let name = property(kIOHIDProductKey) ?? "Logitech mouse"

        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            if result == kIOReturnNotPermitted { needsInputMonitoring = true }
            blocked[device] = .failed(name, result == kIOReturnNotPermitted
                ? "Allow Input Monitoring to use this mouse."
                : String(format: "Couldn’t open the mouse (0x%08x). Another app may be controlling it.", UInt32(bitPattern: result)))
            publishStatus()
            return
        }
        needsInputMonitoring = false

        let hub = HIDPPHub(isReceiver: isReceiver, name: name) { report in
            let status = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(report[0]), report, report.count)
            guard status == kIOReturnSuccess else { throw NSError(domain: NSMachErrorDomain, code: Int(status)) }
        }
        for session in hub.sessions {
            session.onEvent = { [weak self] in self?.onEvent?($0) }
            session.onInfo = { [weak self] in self?.publishStatus() }
            session.onState = { [weak self] _ in self?.publishStatus() }
        }
        let size = max(property(kIOHIDMaxInputReportSizeKey) ?? 64, 64)
        let connection = Connection(hub: hub, link: Link(product: product, isReceiver: isReceiver), bufferSize: size)
        connections[device] = connection

        IOHIDDeviceRegisterInputReportCallback(device, connection.buffer, size, { context, _, _, _, id, bytes, length in
            // Ordinary mouse reports can also arrive here; drop them before doing any work.
            guard id == 0x10 || id == 0x11 else { return }
            let hub = Unmanaged<HIDPPHub>.fromOpaque(context!).takeUnretainedValue()
            let report = Array(UnsafeBufferPointer(start: bytes, count: length))
            MainActor.assumeIsolated { hub.receive(report) }
        }, Unmanaged.passUnretained(hub).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        hub.start(buttons, preferences: preferences)
        publishStatus()
    }

    private func detach(_ device: IOHIDDevice) {
        blocked[device] = nil
        if blocked.isEmpty { needsInputMonitoring = false }
        if let connection = connections.removeValue(forKey: device) {
            connection.hub.close()
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        publishStatus()
    }

    /// Reports whichever device is furthest along.
    private func publishStatus() {
        let statuses = Array(blocked.values) + connections.values.flatMap { connection in
            connection.hub.sessions.map { session -> Status in
                let name = session.name ?? "Logitech mouse"
                return switch session.state {
                case .configuring: .connecting(name)
                case .ready(let limits): .ready(name, limits)
                case .failed(let reason): .failed(name, reason)
                case .offline, .notAMouse: .waiting
                }
            }
        }
        let ready = connections.values.lazy.compactMap { connection in
            connection.hub.sessions.first { if case .ready = $0.state { true } else { false } }.map { ($0.info, connection.link) }
        }.first
        onInfo?(ready?.0, ready?.1)
        onMice?(Set(connections.values.flatMap(\.hub.sessions).compactMap { session in
            guard case .ready = session.state else { return nil }
            return KnownMouse(unitID: session.unitID, name: session.name ?? "Logitech mouse")
        }))
        onStatus?(statuses.max { $0.priority < $1.priority } ?? .searching)
    }
}
