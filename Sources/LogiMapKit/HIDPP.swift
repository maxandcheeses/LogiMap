import Foundation

/// Minimal HID++ 2.0 client for one mouse, either on Bluetooth or in a USB receiver slot.
///
/// Long report layout: [0x11, device index, feature index, function << 4 | software id, 16 params].
/// Replies echo the header. Unsolicited events carry software id 0.
@MainActor
final class HIDPPClient {
    enum Failure: Error, Equatable {
        case timeout, unsupportedFeature, device(UInt8)
        /// The receiver has no awake device in this slot.
        case unreachable
    }

    static let reportID: UInt8 = 0x11
    static let reportLength = 20
    /// Index of a directly connected device; receivers use 1...6.
    nonisolated static let direct: UInt8 = 0xFF
    private static let softwareID: UInt8 = 0x0A

    var onEvent: ((_ featureIndex: UInt8, _ event: UInt8, _ params: [UInt8]) -> Void)?

    let deviceIndex: UInt8

    private struct Pending {
        let token: Int
        let continuation: CheckedContinuation<[UInt8], Error>
    }
    private var pending: [UInt16: Pending] = [:]
    private var nextToken = 0
    private let timeout: Duration
    private let send: ([UInt8]) throws -> Void

    init(deviceIndex: UInt8 = direct, timeout: Duration = .seconds(2), send: @escaping ([UInt8]) throws -> Void) {
        self.deviceIndex = deviceIndex
        self.timeout = timeout
        self.send = send
    }

    private func report(_ feature: UInt8, _ function: UInt8, _ params: [UInt8]) -> [UInt8] {
        let bytes = [Self.reportID, deviceIndex, feature, function << 4 | Self.softwareID] + params
        return bytes + Array(repeating: 0, count: Self.reportLength - bytes.count)
    }

    /// Callers must not issue the same feature + function concurrently.
    func request(_ feature: UInt8, _ function: UInt8, _ params: [UInt8] = []) async throws -> [UInt8] {
        let key = UInt16(feature) << 8 | UInt16(function << 4 | Self.softwareID)
        nextToken += 1
        let token = nextToken
        return try await withCheckedThrowingContinuation { continuation in
            pending.removeValue(forKey: key)?.continuation.resume(throwing: CancellationError())
            pending[key] = Pending(token: token, continuation: continuation)
            do {
                try send(report(feature, function, params))
            } catch {
                pending.removeValue(forKey: key)?.continuation.resume(throwing: error)
                return
            }
            Task { [weak self, timeout] in
                try? await Task.sleep(for: timeout)
                guard let self, self.pending[key]?.token == token else { return }
                self.pending.removeValue(forKey: key)?.continuation.resume(throwing: Failure.timeout)
            }
        }
    }

    /// Sends without waiting for the reply; used while shutting down.
    func post(_ feature: UInt8, _ function: UInt8, _ params: [UInt8]) {
        try? send(report(feature, function, params))
    }

    /// Looks up a feature's index through the root feature.
    func index(of feature: UInt16) async throws -> UInt8 {
        let reply = try await request(0, 0, [UInt8(feature >> 8), UInt8(feature & 0xFF)])
        guard reply[0] != 0 else { throw Failure.unsupportedFeature }
        return reply[0]
    }

    func receive(_ report: [UInt8]) {
        guard report.count >= Self.reportLength, report[0] == Self.reportID else { return }
        if report[2] == 0xFF { // error: [.., 0xFF, feature, function|swid, code]
            let key = UInt16(report[3]) << 8 | UInt16(report[4])
            pending.removeValue(forKey: key)?.continuation.resume(throwing: Failure.device(report[5]))
            return
        }
        let params = Array(report[4..<Self.reportLength])
        if report[3] & 0x0F == 0 {
            onEvent?(report[2], report[3] >> 4, params)
        } else {
            let key = UInt16(report[2]) << 8 | UInt16(report[3])
            pending.removeValue(forKey: key)?.continuation.resume(returning: params)
        }
    }

    /// The receiver couldn't deliver a request: [0x10, slot, 0x8F, feature, function|swid, code].
    func receiveDeliveryError(_ report: [UInt8]) {
        let key = UInt16(report[3]) << 8 | UInt16(report[4])
        pending.removeValue(forKey: key)?.continuation.resume(throwing: Failure.unreachable)
    }

    func cancelAll() {
        let waiting = pending.values
        pending.removeAll()
        waiting.forEach { $0.continuation.resume(throwing: CancellationError()) }
    }
}

/// Settings and state read from the mouse itself.
struct MouseInfo: Equatable {
    struct DPI: Equatable {
        var current: Int
        var standard: Int
        var range: ClosedRange<Int>
        var step: Int
    }
    struct Wheel: Equatable {
        var mode: WheelMode
        /// The mouse's own threshold for automatic mode.
        var standard: Int

        /// Payload of getRatchetControlMode: 1 free / 2 ratchet, threshold (50 and up: never lets go), default.
        init(_ params: [UInt8]) {
            standard = (1..<50).contains(params[2]) ? Int(params[2]) : 10
            mode = params[0] == 1 ? .freeSpin : params[1] >= 50 ? .ratchet : .automatic(max(Int(params[1]), 1))
        }
        init(mode: WheelMode, standard: Int) { (self.mode, self.standard) = (mode, standard) }
    }
    var dpi: DPI?
    var wheel: Wheel?
    var thumbWheelReversed: Bool?
    var battery: Int?
    /// The mouse only knows a few levels, so its percentages are nominal.
    var batteryIsCoarse = false
    /// On external power, including once full.
    var charging = false
    var fullyCharged = false

    /// Payload of getSensorDpiList: a list of values, or low, 0xE000 | step, high.
    static func parseDPIList(_ params: [UInt8]) -> (range: ClosedRange<Int>, step: Int)? {
        let words = stride(from: 1, to: params.count - 1, by: 2).map { Int(params[$0]) << 8 | Int(params[$0 + 1]) }
            .prefix { $0 != 0 }
        let values = words.filter { $0 < 0xE000 }
        guard let low = values.min(), let high = values.max(), low < high else { return nil }
        return (low...high, max(words.first { $0 >= 0xE000 }.map { $0 & 0x1FFF } ?? 50, 1))
    }
}

/// Diverts buttons (and pointer movement while one is held) from the mouse to this app.
/// Diversion is volatile: the mouse forgets it when it power-cycles, so `configure` is re-run then.
@MainActor
final class ButtonSession {
    enum Event: Equatable {
        case press(MouseButton)
        case move(MouseButton, dx: Int, dy: Int)
        case release(MouseButton)
    }
    enum Limit: Equatable { case unavailable, clickOnly }
    enum State: Equatable {
        case configuring
        /// Lists buttons this mouse can't fully remap.
        case ready([MouseButton: Limit])
        case failed(String)
        /// Nothing awake in this receiver slot.
        case offline
        /// The receiver slot holds something without mouse buttons, such as a keyboard.
        case notAMouse
    }

    private(set) var state: State { didSet { onState?(state) } }
    private(set) var name: String?
    /// Differs between two mice of the same model, and is the same over a receiver and Bluetooth. Old mice have none.
    private(set) var unitID: String?
    private var checkedUnitID = false
    private(set) var info = MouseInfo() { didSet { if info != oldValue { onInfo?() } } }
    var onInfo: (() -> Void)?
    /// Applied whenever the mouse connects.
    var preferences = MousePreferences()
    private var dpiIndex: UInt8?
    private var wheel: (index: UInt8, read: UInt8, write: UInt8)?
    private var thumbWheelIndex: UInt8?
    private var battery: (index: UInt8, unified: Bool)?
    var onEvent: ((Event) -> Void)?
    var onState: ((State) -> Void)?
    let client: HIDPPClient

    private static let reprogControls: UInt16 = 0x1B04
    private static let wirelessStatus: UInt16 = 0x1D4B
    private static let deviceInformation: UInt16 = 0x0003
    private static let deviceName: UInt16 = 0x0005
    private static let adjustableDPI: UInt16 = 0x2201
    private static let smartShift: UInt16 = 0x2110
    private static let smartShiftEnhanced: UInt16 = 0x2111 // MX Master 3S: same payload, functions moved by one
    private static let thumbWheel: UInt16 = 0x2150
    private static let batteryStatus: UInt16 = 0x1000
    private static let unifiedBattery: UInt16 = 0x1004
    // setCtrlIdReporting flags: each value bit is paired with a "change this" bit.
    private static let divertButton: UInt8 = 0x01 | 0x02 | 0x20
    private static let divertButtonAndMovement: UInt8 = 0x01 | 0x02 | 0x10 | 0x20
    private static let undivert: UInt8 = 0x02 | 0x20
    private static let busy: UInt8 = 0x08

    private struct Capabilities { let divertable: Bool, movement: Bool }

    private var controlsIndex: UInt8?
    private var statusIndex: UInt8?
    private var capabilities: [MouseButton: Capabilities]?
    private var diverted: Set<MouseButton> = []
    private var wanted: [MouseButton: Bool] = [:]
    /// Oldest first; movement belongs to the most recent press.
    private var pressed: [MouseButton] = []
    private var task: Task<Void, Never>?
    private let retryDelay: Duration

    private var inReceiver: Bool { client.deviceIndex != HIDPPClient.direct }

    init(client: HIDPPClient, name: String? = nil, retryDelay: Duration = .seconds(1)) {
        self.client = client
        self.name = name
        state = client.deviceIndex == HIDPPClient.direct ? .configuring : .offline
        self.retryDelay = retryDelay
        client.onEvent = { [weak self] in self?.handle(feature: $0, event: $1, params: $2) }
    }

    /// Takes over the given buttons (value: movement too) and hands every other one back to the mouse.
    func configure(_ buttons: [MouseButton: Bool]) {
        wanted = buttons
        let previous = task
        previous?.cancel()
        task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await apply()
        }
    }

    /// The receiver reported that this slot's device connected or went away.
    func linkChanged(up: Bool, sameDevice: Bool) {
        if !sameDevice { 
            (controlsIndex, statusIndex, capabilities, name, diverted) = (nil, nil, nil, nil, [])
            (unitID, checkedUnitID) = (nil, false)
            (dpiIndex, wheel, thumbWheelIndex, battery, info) = (nil, nil, nil, nil, MouseInfo())
        }
        if up {
            configure(wanted)
        } else {
            task?.cancel()
            client.cancelAll()
            pressed = []
            state = .offline
        }
    }

    /// Synchronously restores normal behaviour, for app termination.
    func restore() {
        task?.cancel()
        if let controlsIndex {
            diverted.forEach { client.post(controlsIndex, 3, Self.params($0, Self.undivert)) }
        }
        diverted = []
    }

    func close() {
        task?.cancel()
        client.cancelAll()
        pressed = []
    }

    private static func params(_ button: MouseButton, _ flags: UInt8) -> [UInt8] {
        [UInt8(button.rawValue >> 8), UInt8(button.rawValue & 0xFF), flags]
    }

    private func apply() async {
        pressed = [] // a release may never arrive for these
        for attempt in 1...3 {
            do {
                let limits = try await setUp()
                if Task.isCancelled { return }
                state = .ready(limits)
                // Extras; the buttons already work.
                await loadInfo()
                if !Task.isCancelled { await reapplyPreferences() }
                return
            } catch HIDPPClient.Failure.unsupportedFeature {
                state = inReceiver ? .notAMouse : .failed("This mouse doesn’t support remapping.")
                return
            } catch {
                if Task.isCancelled { return }
                if attempt == 3 {
                    state = error as? HIDPPClient.Failure == .unreachable
                        ? .offline : .failed("The mouse didn’t respond. Move it to wake it, then retry.")
                } else { try? await Task.sleep(for: retryDelay) }
                if Task.isCancelled { return }
            }
        }
    }

    private func setUp() async throws -> [MouseButton: Limit] {
        let controls: UInt8
        if let known = controlsIndex { controls = known } else {
            controls = try await client.index(of: Self.reprogControls)
            controlsIndex = controls
            statusIndex = try? await client.index(of: Self.wirelessStatus)
        }
        let capabilities = try await loadCapabilities(controls)
        if capabilities.isEmpty { throw HIDPPClient.Failure.unsupportedFeature }
        if name == nil { name = try? await loadName() }
        if !checkedUnitID {
            unitID = try await loadUnitID()
            checkedUnitID = true
        }
        try Task.checkCancellation()
        state = .configuring

        for button in diverted where wanted[button] == nil {
            _ = try await client.request(controls, 3, Self.params(button, Self.undivert))
            diverted.remove(button)
        }
        var limits: [MouseButton: Limit] = [:]
        for (button, needsMovement) in wanted {
            guard let capability = capabilities[button], capability.divertable else {
                limits[button] = .unavailable
                continue
            }
            let movement = needsMovement && capability.movement
            if needsMovement, !movement { limits[button] = .clickOnly }
            do {
                // Recorded first, so an interrupted request is still undone later.
                diverted.insert(button)
                _ = try await client.request(controls, 3, Self.params(
                    button, movement ? Self.divertButtonAndMovement : Self.divertButton))
            } catch HIDPPClient.Failure.device(let code) where code != Self.busy {
                diverted.remove(button)
                limits[button] = .unavailable // one refusal shouldn't disable the other buttons
            }
        }
        return limits
    }

    /// Changes settings now, after any setup in progress.
    func apply(_ new: MousePreferences) {
        let old = preferences
        preferences = new
        enqueue { [self] in
            if new.dpi != old.dpi, let dpi = new.dpi ?? info.dpi?.standard { await writeDPI(dpi) }
            if new.wheel != old.wheel, let wheel = new.wheel { await writeWheel(wheel) }
            if new.thumbWheelReversed != old.thumbWheelReversed { await writeThumbWheel(reversed: new.thumbWheelReversed ?? false) }
        }
    }

    /// Re-reads values the mouse can change by itself, such as the wheel mode button.
    func refreshInfo() { enqueue { [self] in await loadInfo() } }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        guard case .ready = state else { return } // setup will read and apply everything
        let previous = task
        task = Task {
            await previous?.value
            if !Task.isCancelled { await work() }
        }
    }

    private func reapplyPreferences() async {
        if let dpi = preferences.dpi, dpi != info.dpi?.current { await writeDPI(dpi) }
        // In a ratchet mode, leave a mouse switched to free spin with its button as it is.
        if let wanted = preferences.wheel, let now = info.wheel?.mode, wanted != now,
           wanted == .freeSpin || now != .freeSpin { await writeWheel(wanted) }
        if let reversed = preferences.thumbWheelReversed, reversed != info.thumbWheelReversed {
            await writeThumbWheel(reversed: reversed)
        }
    }

    private func writeWheel(_ mode: WheelMode) async {
        guard let wheel else { return }
        let params: [UInt8] = switch mode {
        case .automatic(let threshold): [2, UInt8(min(max(threshold, 1), 49))]
        case .ratchet: [2, 0xFF]
        case .freeSpin: [1, 0] // 0 keeps the threshold
        }
        _ = try? await client.request(wheel.index, wheel.write, params)
        await readWheel()
    }

    private func readWheel() async {
        guard let wheel, let reply = try? await client.request(wheel.index, wheel.read) else { return }
        info.wheel = .init(reply)
    }

    private func writeThumbWheel(reversed: Bool) async {
        guard let thumbWheelIndex else { return }
        _ = try? await client.request(thumbWheelIndex, 2, [0, reversed ? 1 : 0]) // 0: normal scrolling
        await readThumbWheel()
    }

    private func readThumbWheel() async {
        guard let thumbWheelIndex, let reply = try? await client.request(thumbWheelIndex, 1) else { return }
        info.thumbWheelReversed = reply[1] & 0x01 != 0
    }

    private func writeDPI(_ dpi: Int) async {
        guard let dpiIndex, let range = info.dpi?.range else { return }
        let value = min(max(dpi, range.lowerBound), range.upperBound)
        guard (try? await client.request(dpiIndex, 3, [0, UInt8(value >> 8), UInt8(value & 0xFF)])) != nil else { return }
        await readDPI()
    }

    private func readDPI() async {
        guard let dpiIndex, let now = try? await client.request(dpiIndex, 2, [0]) else { return }
        func word(_ i: Int) -> Int { Int(now[i]) << 8 | Int(now[i + 1]) }
        info.dpi?.current = word(1)
        info.dpi?.standard = word(3) == 0 ? 1000 : word(3)
    }

    private func loadInfo() async {
        if dpiIndex == nil, let index = try? await client.index(of: Self.adjustableDPI),
           let list = try? await client.request(index, 1, [0]), let (range, step) = MouseInfo.parseDPIList(list) {
            dpiIndex = index
            info.dpi = .init(current: 1000, standard: 1000, range: range, step: step)
        }
        await readDPI()

        if wheel == nil {
            if let index = try? await client.index(of: Self.smartShift) { wheel = (index, 0, 1) }
            else if let index = try? await client.index(of: Self.smartShiftEnhanced) { wheel = (index, 1, 2) }
        }
        await readWheel()
        if thumbWheelIndex == nil { thumbWheelIndex = try? await client.index(of: Self.thumbWheel) }
        await readThumbWheel()

        if battery == nil {
            if let index = try? await client.index(of: Self.batteryStatus) {
                battery = (index, false)
                if let capability = try? await client.request(index, 1) {
                    // Number of levels, then flags; 0x02 means it measures real percentages.
                    info.batteryIsCoarse = (1..<10).contains(capability[0]) && capability[1] & 0x02 == 0
                }
            }
            else if let index = try? await client.index(of: Self.unifiedBattery) { battery = (index, true) }
        }
        if let battery, let reply = try? await client.request(battery.index, battery.unified ? 1 : 0) { readBattery(reply) }
    }

    /// Both battery features report level, a secondary level, then status. Being on power is 1...4
    /// (charging to slow charging) in the older one and 1...3 (charging to full) in the unified one.
    private func readBattery(_ params: [UInt8]) {
        info.battery = params[0] == 0 ? nil : Int(params[0])
        info.fullyCharged = params[2] == 3 // "charge complete" in both
        info.charging = (1...(battery?.unified == true ? 3 : 4)).contains(params[2])
    }

    /// Nil if the mouse has none. A mouse that didn't answer throws instead, so it's never mistaken for one without.
    private func loadUnitID() async throws -> String? {
        do {
            let reply = try await client.request(try await client.index(of: Self.deviceInformation), 0)
            let id = reply[1...4]
            return Set(id) == [0] || Set(id) == [0xFF] ? nil : id.map { String(format: "%02X", $0) }.joined()
        } catch HIDPPClient.Failure.unsupportedFeature {
            return nil
        } catch HIDPPClient.Failure.device(let code) where code != Self.busy {
            return nil
        }
    }

    private func loadName() async throws -> String {
        let feature = try await client.index(of: Self.deviceName)
        let length = Int(try await client.request(feature, 0)[0])
        var bytes: [UInt8] = []
        while bytes.count < length {
            bytes += try await client.request(feature, 1, [UInt8(bytes.count)])
        }
        return String(decoding: bytes.prefix(length), as: UTF8.self)
    }

    private func loadCapabilities(_ controls: UInt8) async throws -> [MouseButton: Capabilities] {
        if let capabilities { return capabilities }
        var found: [MouseButton: Capabilities] = [:]
        for i in 0..<(try await client.request(controls, 0)[0]) {
            let info = try await client.request(controls, 1, [i])
            if let button = MouseButton(rawValue: UInt16(info[0]) << 8 | UInt16(info[1])) {
                found[button] = Capabilities(divertable: info[4] & 0x20 != 0, movement: info[8] & 0x01 != 0)
            }
        }
        capabilities = found
        return found
    }

    private func handle(feature: UInt8, event: UInt8, params: [UInt8]) {
        func uint16(_ i: Int) -> UInt16 { UInt16(params[i]) << 8 | UInt16(params[i + 1]) }

        if feature == statusIndex || state == .offline {
            // The mouse woke or reconnected and lost its volatile settings.
            configure(wanted)
        } else if let battery, feature == battery.index, event == 0 {
            readBattery(params)
        } else if feature == controlsIndex, event == 0 {
            // Payload lists up to four diverted controls that are currently held.
            let down = stride(from: 0, to: 8, by: 2).compactMap { MouseButton(rawValue: uint16($0)) }
                .filter(diverted.contains)
            for button in pressed where !down.contains(button) {
                pressed.removeAll { $0 == button }
                onEvent?(.release(button))
            }
            for button in down where !pressed.contains(button) {
                pressed.append(button)
                onEvent?(.press(button))
            }
        } else if feature == controlsIndex, event == 1, let button = pressed.last(where: { wanted[$0] == true }) {
            onEvent?(.move(button, dx: Int(Int16(bitPattern: uint16(0))), dy: Int(Int16(bitPattern: uint16(2)))))
        }
    }
}
