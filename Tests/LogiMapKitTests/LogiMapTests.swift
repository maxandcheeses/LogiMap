import AppKit
import SwiftUI
import XCTest
@testable import LogiMapKit

/// Lets tests name a mouse that has no ID.
extension KnownMouse: @retroactive ExpressibleByStringLiteral {
    public init(stringLiteral name: String) { self.init(unitID: nil, name: name) }
}

/// Answers HID++ requests the way an MX Master 3 does, with volatile diversion state.
@MainActor
private final class FakeMouse {
    static let controls: UInt8 = 8, status: UInt8 = 4
    // Control list from a real MX Master 3 (Solaar docs/devices).
    var cids: [UInt16] = [0x50, 0x51, 0x52, 0x53, 0x56, 0xC3, 0xC4, 0xD7]
    var refused: Set<UInt16> = [], clickOnly: Set<UInt16> = []
    /// Control ID to the reporting flags in force.
    var diverted: [UInt16: UInt8] = [:]
    var dropRequests = 0
    var client: HIDPPClient!
    var index: UInt8 = 0xFF
    var dpi = 1000
    var unitID: [UInt8]? = [0x1A, 0x2B, 0x3C, 0x4D]
    var batteryCapability: [UInt8] = [4, 4, 192, 120, 5]
    var wheel: [UInt8] = [2, 10], thumbReversed = false
    /// Set to answer through a receiver instead of straight to `client`.
    var deliver: (([UInt8]) -> Void)?

    private func reply(_ bytes: [UInt8]) {
        Task { if let deliver { deliver(bytes) } else { client.receive(bytes) } }
    }

    func handle(_ r: [UInt8]) {
        XCTAssertEqual(r.count, 20)
        XCTAssertEqual(Array(r[0...1]), [0x11, index])
        if dropRequests > 0 { dropRequests -= 1; return }
        var params = [UInt8](repeating: 0, count: 16)
        switch (r[2], r[3] >> 4) {
        case (0, 0):
            let feature = UInt16(r[4]) << 8 | UInt16(r[5])
            params[0] = feature == 0x1B04 ? Self.controls : feature == 0x1D4B ? Self.status : feature == 0x0005 ? 3 : feature == 0x0003 ? (unitID == nil ? 0 : 2) : feature == 0x2201 ? 12 : feature == 0x1000 ? 7 : feature == 0x2110 ? 13 : feature == 0x2150 ? 15 : 0
        case (2, 0): params.replaceSubrange(0..<5, with: [3] + unitID!)
        case (13, 0): params.replaceSubrange(0..<3, with: wheel + [10])
        case (13, 1):
            if r[4] != 0 { wheel[0] = r[4] }
            if r[5] != 0 { wheel[1] = r[5] }
        case (15, 1): params[1] = thumbReversed ? 1 : 0
        case (15, 2):
            XCTAssertEqual(r[4], 0, "thumb wheel keeps scrolling normally")
            thumbReversed = r[5] == 1
        // DPI and battery replies as read from the user's MX Master 3.
        case (12, 1): params.replaceSubrange(0..<7, with: [0, 0, 200, 224, 50, 15, 160])
        case (12, 2): params.replaceSubrange(0..<5, with: [0, UInt8(dpi >> 8), UInt8(dpi & 0xFF), 3, 232])
        case (12, 3): dpi = Int(r[5]) << 8 | Int(r[6])
        case (7, 0): params.replaceSubrange(0..<3, with: [50, 20, 0])
        case (7, 1): params.replaceSubrange(0..<5, with: batteryCapability)
        case (3, 0): params[0] = 11
        case (3, 1): params = Array("MX Master 3".utf8) + [0, 0, 0, 0, 0]
        case (Self.controls, 0): params[0] = UInt8(cids.count)
        case (Self.controls, 1):
            let cid = cids[Int(r[4])]
            params[0] = UInt8(cid >> 8); params[1] = UInt8(cid & 0xFF)
            if cid >= 0x52 { params[4] = 0x31; params[8] = clickOnly.contains(cid) ? 0 : 0x01 }
        case (Self.controls, 3):
            let cid = UInt16(r[4]) << 8 | UInt16(r[5])
            if refused.contains(cid) {
                let error = [0x11, index, 0xFF, r[2], r[3], 0x05] + [UInt8](repeating: 0, count: 14)
                reply(error)
                return
            }
            diverted[cid] = r[6] == 0x22 ? nil : r[6]
            params = Array(r[4...])
        default: XCTFail("unexpected request \(r)")
        }
        reply(Array(r[0...3]) + params)
    }

    func emit(_ feature: UInt8, _ event: UInt8, _ params: [UInt8]) {
        let bytes = [0x11, index, feature, event << 4] + params
        let report = bytes + [UInt8](repeating: 0, count: 20 - bytes.count)
        if let deliver { deliver(report) } else { client.receive(report) }
    }
}

@MainActor
final class SessionTests: XCTestCase {
    private var mouse: FakeMouse!
    private var session: ButtonSession!
    private var states: [ButtonSession.State] = []
    private var events: [ButtonSession.Event] = []

    override func setUp() async throws {
        let mouse = FakeMouse()
        mouse.client = HIDPPClient(timeout: .milliseconds(50)) { mouse.handle($0) }
        session = ButtonSession(client: mouse.client, retryDelay: .milliseconds(5))
        session.onState = { [unowned self] in states.append($0) }
        session.onEvent = { [unowned self] in events.append($0) }
        self.mouse = mouse
    }

    private func wait(for state: ButtonSession.State) async throws {
        for _ in 0..<200 where states.last != state { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(states.last, state)
    }

    func testUnitID() async throws {
        mouse.dropRequests = 2 // a sleepy mouse isn't one without an ID
        session.configure([.thumb: true])
        try await wait(for: .ready([:]))
        XCTAssertEqual(session.unitID, "1A2B3C4D")
        mouse.unitID = [1, 2, 3, 4]
        session.linkChanged(up: true, sameDevice: false)
        for _ in 0..<200 where session.unitID != "01020304" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(session.unitID, "01020304", "another mouse in the same slot")
    }

    func testMouseWithoutUnitIDStillWorks() async throws {
        for id in [nil, [0, 0, 0, 0], [255, 255, 255, 255]] as [[UInt8]?] {
            mouse.unitID = id
            states = []
            session.linkChanged(up: true, sameDevice: false)
            try await wait(for: .ready([:]))
            XCTAssertNil(session.unitID)
        }
    }

    func testThumbButtonClickAndSwipe() async throws {
        session.configure([.thumb: true])
        try await wait(for: .ready([:]))
        XCTAssertEqual(mouse.diverted, [0xC3: 0x33])
        press(0xC3)
        mouse.emit(FakeMouse.controls, 1, [0xFF, 0x9C, 0x00, 0x05])
        press()
        XCTAssertEqual(events, [.press(.thumb), .move(.thumb, dx: -100, dy: 5), .release(.thumb)])
    }

    func testEveryButtonCanBeMappedAtOnce() async throws {
        session.configure(Dictionary(uniqueKeysWithValues: MouseButton.allCases.map { ($0, $0 == .thumb) }))
        try await wait(for: .ready([:]))
        XCTAssertEqual(mouse.diverted, [0xC3: 0x33, 0x52: 0x23, 0x53: 0x23, 0x56: 0x23, 0xC4: 0x23])
        for button in MouseButton.allCases { press(button.rawValue); press() }
        XCTAssertEqual(events, MouseButton.allCases.flatMap { [.press($0), .release($0)] })
    }

    func testOverlappingPresses() async throws {
        session.configure([.thumb: true, .back: false])
        try await wait(for: .ready([:]))
        press(0xC3); press(0xC3, 0x53)
        mouse.emit(FakeMouse.controls, 1, [0, 9, 0, 0])
        press(0x53); press()
        XCTAssertEqual(events, [.press(.thumb), .press(.back), .move(.thumb, dx: 9, dy: 0), .release(.thumb), .release(.back)])
    }

    func testChangingAndPausingHandsButtonsBack() async throws {
        session.configure([.thumb: true, .middle: false])
        try await wait(for: .ready([:]))
        session.configure([.back: true])
        try await settle()
        XCTAssertEqual(mouse.diverted, [0x53: 0x33])
        session.configure([:])
        try await settle()
        XCTAssertEqual(mouse.diverted, [:])
    }

    func testOneRefusedButtonDoesNotBreakTheOthers() async throws {
        mouse.refused = [0xC4]
        session.configure([.thumb: true, .wheelMode: false])
        try await wait(for: .ready([.wheelMode: .unavailable]))
        XCTAssertEqual(mouse.diverted, [0xC3: 0x33])
    }

    func testMissingButtonAndClickOnlyButtonAreReported() async throws {
        mouse.cids.removeAll { $0 == 0xC4 }
        mouse.clickOnly = [0x52]
        session.configure([.wheelMode: false, .middle: true])
        try await wait(for: .ready([.wheelMode: .unavailable, .middle: .clickOnly]))
        XCTAssertEqual(mouse.diverted, [0x52: 0x23])
    }

    func testRetriesWhenMouseIsAsleep() async throws {
        mouse.dropRequests = 1
        session.configure([.thumb: true])
        try await wait(for: .ready([:]))
        XCTAssertEqual(mouse.diverted, [0xC3: 0x33])
    }

    func testReadsAndSetsSensitivityAndBattery() async throws {
        session.configure([.thumb: true])
        try await settle()
        XCTAssertEqual(session.info, MouseInfo(dpi: .init(current: 1000, standard: 1000, range: 200...4000, step: 50),
                                               wheel: .init(mode: .automatic(10), standard: 10), thumbWheelReversed: false, battery: 50, batteryIsCoarse: true))
        session.apply(.init(dpi: 1600))
        try await settle()
        XCTAssertEqual(mouse.dpi, 1600)
        XCTAssertEqual(session.info.dpi?.current, 1600)
        session.apply(.init(dpi: 99999))
        try await settle()
        XCTAssertEqual(mouse.dpi, 4000, "kept within the mouse's range")
        session.apply(.init())
        try await settle()
        XCTAssertEqual(mouse.dpi, 1000, "reset returns to the mouse's standard")
        mouse.emit(7, 0, [80, 50, 1])
        XCTAssertEqual(session.info.battery, 80)
        XCTAssertTrue(session.info.charging)
        mouse.emit(7, 0, [0, 0, 1]) // some mice report no level on the cable
        XCTAssertNil(session.info.battery)
        XCTAssertTrue(session.info.charging)
        XCTAssertFalse(session.info.fullyCharged)
        mouse.emit(7, 0, [100, 90, 3]) // charge complete
        XCTAssertTrue(session.info.charging)
        XCTAssertTrue(session.info.fullyCharged)
        mouse.emit(7, 0, [90, 50, 0])
        XCTAssertFalse(session.info.fullyCharged)
        XCTAssertFalse(session.info.charging)
    }

    func testMouseWithRealPercentagesIsNotCoarse() async throws {
        mouse.batteryCapability = [100, 0x06, 0, 0, 0]
        session.configure([.thumb: true])
        try await settle()
        XCTAssertFalse(session.info.batteryIsCoarse)
        XCTAssertEqual(session.info.batteryText, "50%")
    }

    func testChosenSensitivityIsReappliedAfterMouseReset() async throws {
        session.preferences.dpi = 800
        session.configure([.thumb: true])
        try await settle()
        XCTAssertEqual(mouse.dpi, 800)
        mouse.dpi = 1000
        mouse.emit(FakeMouse.status, 0, [1, 1, 1])
        try await settle()
        XCTAssertEqual(mouse.dpi, 800)
    }

    func testWheelAndThumbWheelSettings() async throws {
        session.configure([.thumb: true])
        try await settle()
        for (mode, bytes) in [(WheelMode.ratchet, [2, 255]), (.freeSpin, [1, 255]), (.automatic(25), [2, 25])] as [(WheelMode, [UInt8])] {
            session.apply(.init(wheel: mode, thumbWheelReversed: true))
            try await settle()
            XCTAssertEqual(mouse.wheel, bytes)
            XCTAssertEqual(session.info.wheel?.mode, mode)
        }
        XCTAssertTrue(mouse.thumbReversed)
        XCTAssertEqual(session.info.thumbWheelReversed, true)

        // Power cycle: both come back.
        (mouse.wheel, mouse.thumbReversed) = ([2, 10], false)
        mouse.emit(FakeMouse.status, 0, [1, 1, 1])
        try await settle()
        XCTAssertEqual(mouse.wheel, [2, 25])
        XCTAssertTrue(mouse.thumbReversed)

        // Free spin chosen with the mouse's own button survives a reconnect.
        mouse.wheel[0] = 1
        mouse.emit(FakeMouse.status, 0, [1, 1, 1])
        try await settle()
        XCTAssertEqual(mouse.wheel[0], 1)
    }

    func testReportsFailureWhenMouseNeverAnswers() async throws {
        mouse.dropRequests = .max
        session.configure([.thumb: true])
        for _ in 0..<200 { if case .failed = states.last { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("never failed")
    }

    func testReappliesAfterMouseReset() async throws {
        session.configure([.thumb: true, .back: false])
        try await wait(for: .ready([:]))
        mouse.diverted = [:]
        mouse.emit(FakeMouse.status, 0, [1, 1, 1])
        try await settle()
        XCTAssertEqual(mouse.diverted, [0xC3: 0x33, 0x53: 0x23])
    }

    func testRapidReconfigurationEndsInLastState() async throws {
        for button in [MouseButton.thumb, .back, .forward, .thumb, .back] {
            session.configure([button: true])
            await Task.yield()
        }
        try await settle()
        XCTAssertEqual(mouse.diverted, [0x53: 0x33])
    }

    func testQuitRestoresButtons() async throws {
        session.configure([.thumb: true, .middle: false])
        try await wait(for: .ready([:]))
        session.restore()
        XCTAssertEqual(mouse.diverted, [:])
    }

    private func press(_ cids: UInt16...) {
        mouse.emit(FakeMouse.controls, 0, cids.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(200))
        try await wait(for: .ready([:]))
    }
}

/// A Unifying receiver with the mouse in slot 1 and nothing in the other slots.
@MainActor
final class ReceiverTests: XCTestCase {
    private let mouse = FakeMouse()
    private var hub: HIDPPHub!
    private var awake = true
    private var notificationsOn = false
    private var events: [ButtonSession.Event] = []
    private var session: ButtonSession { hub.sessions[0] }

    override func setUp() async throws {
        mouse.index = 1
        mouse.deliver = { [unowned self] in hub.receive($0) }
        hub = HIDPPHub(isReceiver: true, name: nil, timeout: .milliseconds(50), retryDelay: .milliseconds(5)) { [unowned self] r in
            if r[0] == 0x10 { notificationsOn = r == [0x10, 0xFF, 0x80, 0, 0, 1, 0]; return }
            if r[1] == 1, awake { mouse.handle(r); return }
            let error: [UInt8] = [0x10, r[1], 0x8F, r[2], r[3], 0x09, 0] // as sent by a real C52B receiver
            Task { hub.receive(error) }
        }
        session.onEvent = { [unowned self] in events.append($0) }
    }

    private func wait(for state: ButtonSession.State) async throws {
        for _ in 0..<200 where session.state != state { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(session.state, state)
    }

    func testFindsMouseAndReportsThumbSwipe() async throws {
        hub.start([.thumb: true])
        try await wait(for: .ready([:]))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(notificationsOn)
        XCTAssertEqual(session.name, "MX Master 3")
        XCTAssertEqual(mouse.diverted, [0xC3: 0x33])
        XCTAssertTrue(hub.sessions.dropFirst().allSatisfy { $0.state == .offline })
        mouse.emit(FakeMouse.controls, 0, [0, 0xC3])
        mouse.emit(FakeMouse.controls, 1, [0, 50, 0, 0])
        mouse.emit(FakeMouse.controls, 0, [])
        XCTAssertEqual(events, [.press(.thumb), .move(.thumb, dx: 50, dy: 0), .release(.thumb)])
    }

    func testPicksUpMouseThatWakesLater() async throws {
        awake = false
        hub.start([.thumb: true])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(session.state, .offline)
        awake = true
        hub.receive([0x10, 1, 0x41, 0x04, 0x02, 0x82, 0x40])
        try await wait(for: .ready([:]))
        XCTAssertEqual(mouse.diverted, [0xC3: 0x33])
        hub.receive([0x10, 1, 0x41, 0x04, 0x42, 0x82, 0x40]) // link lost
        XCTAssertEqual(session.state, .offline)
    }

    func testKeyboardInSlotIsIgnored() async throws {
        mouse.cids = [0xE0, 0xE1]
        hub.start([.thumb: true])
        try await wait(for: .notAMouse)
        XCTAssertEqual(mouse.diverted, [:])
    }
}

final class LogicTests: XCTestCase {
    func testGestures() {
        for (dx, dy, expected) in [(-10, 2, Gesture.left), (10, 0, .right), (3, -10, .up), (0, 10, .down)] {
            var r = GestureRecognizer(threshold: 50)
            r.press()
            let fired = (0..<20).compactMap { _ in r.move(dx: dx, dy: dy) }
            XCTAssertEqual(fired, [expected], "fires exactly once per press")
            XCTAssertNil(r.release(), "a swipe is not also a click")
        }
        var r = GestureRecognizer(threshold: 50)
        XCTAssertNil(r.move(dx: 500, dy: 0))
        r.press()
        XCTAssertNil(r.move(dx: 900, dy: 0), "bogus first report is ignored")
        XCTAssertNil(r.move(dx: 5, dy: 5))
        XCTAssertEqual(r.release(), .click)
        XCTAssertNil(r.release())
    }

    func testConfigRoundTrip() throws {
        var config = Config()
        config[.back].customized = true
        config[.back][.click] = .shortcut(KeyCombo(keyCode: 0, flags: 0x100000, label: "⌘A"))
        config.wheel = .automatic(20)
        config.thumbWheelReversed = true
        config[.middle][.up] = .openApp("/System/Applications/Notes.app")
        config[.thumb][.down] = .none
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config)), config)
    }

    func testSettingsFromOlderVersionsStillLoad() throws {
        var config = Config()
        config.threshold = 150
        config[.back].customized = true
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "iconVisibility"))
        XCTAssertNotNil(json.removeValue(forKey: "desktopMethod"))
        XCTAssertNotNil(json.removeValue(forKey: "batteryThresholds"))
        XCTAssertNotNil(json.removeValue(forKey: "chargingChangesColor"))
        XCTAssertNotNil(json.removeValue(forKey: "batteryColors"))
        XCTAssertNotNil(json.removeValue(forKey: "pulsing"))
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json)), config)
    }

    @MainActor func testMenuBarIconCanBeHiddenAndRestored() throws {
        guard ProcessInfo.processInfo.environment["UI_TESTS"] != nil else { throw XCTSkip("UI_TESTS not set") }
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.model.config = Config()
        delegate.observeMenuBarIcon()
        XCTAssertNotNil(delegate.statusItem)
        delegate.model.config.iconVisibility = .never
        XCTAssertNil(delegate.statusItem)
        XCTAssertEqual(Config.load().iconVisibility, .never, "choice is remembered")
        // Opening the app again still reaches settings.
        _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        let window = try XCTUnwrap(NSApp.windows.first { $0 is SettingsWindow && $0.isVisible })
        window.close()
        delegate.model.config.iconVisibility = .always
        XCTAssertNotNil(delegate.statusItem)
    }

    func testDefaultsOnlyTakeOverTheThumbButton() {
        var config = Config()
        XCTAssertEqual(config.diversions, [.thumb: true])
        config[.back].customized = true
        XCTAssertEqual(config.diversions, [.thumb: true, .back: false])
        config[.back][.left] = .system(.mute)
        XCTAssertEqual(config.diversions, [.thumb: true, .back: true])
        config.enabled = false
        XCTAssertEqual(config.diversions, [:])
    }

    func testRouterClicksImmediatelyOnlyWithoutSwipes() {
        var config = Config(), router = GestureRouter()
        config[.back].customized = true
        XCTAssertNil(router.handle(.press(.thumb), config: config))
        XCTAssertEqual(router.handle(.press(.back), config: config)?.gesture, .click)
        XCTAssertNil(router.handle(.release(.back), config: config))
        let release = router.handle(.release(.thumb), config: config)
        XCTAssertEqual(release?.button, .thumb)
        XCTAssertEqual(release?.gesture, .click)
    }

    func testIconColorModes() {
        let expected: [(Int, BatteryLevel)] = [(100, .good), (50, .good), (20, .low), (10, .critical), (5, .critical)]
        for (battery, level) in expected {
            XCTAssertNil(IconColorMode.standard.level(battery: battery, thresholds: .init()))
            XCTAssertEqual(IconColorMode.always.level(battery: battery, thresholds: .init()), level)
            XCTAssertEqual(IconColorMode.whenLow.level(battery: battery, thresholds: .init()), level == .good ? nil : level)
        }
        XCTAssertNil(IconColorMode.always.level(battery: nil, thresholds: .init()), "no mouse, no color")
    }

    func testThresholdsOnlyShownWhenTheyMatter() {
        var config = Config()
        XCTAssertFalse(config.showsBatteryColor, "standard mode")
        for mode in [IconColorMode.whenLow, .always] {
            config.iconColor = mode
            config.iconVisibility = .always
            XCTAssertTrue(config.showsBatteryColor)
            config.iconVisibility = .never
            XCTAssertFalse(config.showsBatteryColor, "no icon to color")
        }
    }

    @MainActor func testIconWhileCharging() {
        var config = Config()
        var mouse = MouseInfo(battery: 20, charging: true)
        for mode in IconColorMode.allCases {
            config.iconColor = mode
            XCTAssertEqual(MenuBarIcon.look(config, mouse), .init(level: .charging, bolt: true), "blue with a bolt by default")
        }
        config.chargingChangesColor = false
        XCTAssertEqual(MenuBarIcon.look(config, mouse), .init(level: .low, bolt: true), "battery color, still with a bolt")
        config.iconColor = .standard
        XCTAssertEqual(MenuBarIcon.look(config, mouse), .init(level: nil, bolt: true), "normal look, still with a bolt")
        XCTAssertEqual(MenuBarIcon.look(config, MouseInfo(battery: nil, charging: true)), .init(level: nil, bolt: true))
        mouse.charging = false
        for changesColor in [true, false] {
            config.chargingChangesColor = changesColor
            XCTAssertEqual(MenuBarIcon.look(config, mouse), .init(), "no bolt off the cable")
        }
        XCTAssertTrue(MenuBarIcon.image(.init(level: nil, bolt: true), .init())!.isTemplate)
        XCTAssertFalse(MenuBarIcon.image(.init(level: .low, bolt: true), .init())!.isTemplate)
    }

    func testBatteryText() {
        XCTAssertEqual(MouseInfo(battery: 50, batteryIsCoarse: true).batteryText, "50%")
        XCTAssertEqual(MouseInfo(battery: 73).batteryText, "73%")
        XCTAssertNil(MouseInfo().batteryText)
    }

    func testPowerTextWithoutPercentage() {
        // As reported by the user's MX Master 3 on its cable: level 0, status 1.
        XCTAssertEqual(MouseInfo(battery: nil, charging: true).powerWithoutLevel, "Charging")
        XCTAssertEqual(MouseInfo(battery: nil, charging: true, fullyCharged: true).powerWithoutLevel, "Fully charged")
        XCTAssertNil(MouseInfo(battery: 50, charging: true).powerWithoutLevel)
        XCTAssertNil(MouseInfo().powerWithoutLevel)
    }

    @MainActor func testFullyChargedHasItsOwnColor() {
        var config = Config()
        let full = MouseInfo(battery: 100, charging: true, fullyCharged: true)
        for mode in IconColorMode.allCases {
            config.iconColor = mode
            XCTAssertEqual(MenuBarIcon.look(config, full), .init(level: .charged, bolt: true))
        }
        config.batteryColors[.charged] = .systemPurple
        XCTAssertNotEqual(config.batteryColors[.charged], config.batteryColors[.good], "separate from a good battery")
        XCTAssertEqual(config.batteryColors[.good], .systemGreen)
        config.chargingChangesColor = false
        config.iconColor = .standard
        XCTAssertEqual(MenuBarIcon.look(config, full), .init(level: nil, bolt: true))
        config.chargingChangesColor = true
        XCTAssertEqual(MenuBarIcon.look(config, MouseInfo(battery: 100)), .init(), "full but unplugged")
    }

    @MainActor func testBoltHasItsOwnColor() throws {
        // Counts solid pixels by their strongest color channel.
        func count(_ look: MenuBarIcon.Look, _ colors: BatteryColors, colorsBolt: Bool = true) throws -> (red: Int, green: Int, blue: Int, grey: Int) {
            let image = try XCTUnwrap(MenuBarIcon.image(look, colors, colorsBolt: colorsBolt))
            let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            var total = (red: 0, green: 0, blue: 0, grey: 0)
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.9 else { continue }
                    let strongest = max(c.redComponent, c.greenComponent, c.blueComponent)
                    let weakest = min(c.redComponent, c.greenComponent, c.blueComponent)
                    if strongest - weakest < 0.05 { if strongest < 0.5 { total.grey += 1 } }
                    else if strongest == c.greenComponent { total.green += 1 }
                    else if strongest == c.blueComponent { total.blue += 1 } else { total.red += 1 }
                }
            }
            return total
        }
        var colors = BatteryColors()
        XCTAssertEqual(try count(.init(level: .charging), colors).green, 0)
        XCTAssertFalse(Config().colorsBolt)
        let plain = try count(.init(level: .charging, bolt: true), colors, colorsBolt: false)
        XCTAssertGreaterThan(plain.grey, 0, "dark grey bolt by default")
        XCTAssertEqual(plain.green, 0)
        let charging = try count(.init(level: .charging, bolt: true), colors)
        XCTAssertGreaterThan(charging.green, 0, "green bolt")
        XCTAssertGreaterThan(charging.blue, charging.green, "on a blue mouse")

        colors.bolt = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let restored = try JSONDecoder().decode(BatteryColors.self, from: JSONEncoder().encode(colors))
        XCTAssertTrue(restored.isCustomized)
        XCTAssertEqual(restored[.charged], .systemGreen, "separate from fully charged")
        let custom = try count(.init(level: .charging, bolt: true), restored)
        XCTAssertGreaterThan(custom.red, 0)
        XCTAssertEqual(custom.green, 0)
        XCTAssertTrue(MenuBarIcon.image(.init(bolt: true), colors)!.isTemplate, "plain icon, plain bolt")
    }

    /// Brightness of the solid grey pixels, which on a colored icon are the bolt.
    @MainActor private func boltBrightness(_ image: NSImage?) throws -> CGFloat {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image?.tiffRepresentation)))
        var greys: [CGFloat] = []
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.95 else { continue }
                let parts = [c.redComponent, c.greenComponent, c.blueComponent]
                if parts.max()! - parts.min()! < 0.03 { greys.append(parts[0]) }
            }
        }
        XCTAssertFalse(greys.isEmpty)
        return greys.reduce(0, +) / CGFloat(max(greys.count, 1))
    }

    @MainActor func testIconFollowsMenuBarLook() throws {
        for name in [NSAppearance.Name.aqua, .vibrantLight] { XCTAssertFalse(AppDelegate.isDark(NSAppearance(named: name)!)) }
        for name in [NSAppearance.Name.darkAqua, .vibrantDark] { XCTAssertTrue(AppDelegate.isDark(NSAppearance(named: name)!)) }
        let look = MenuBarIcon.Look(level: .charging, bolt: true)
        XCTAssertLessThan(try boltBrightness(MenuBarIcon.image(look, .init(), dark: false)), 0.45)
        XCTAssertGreaterThan(try boltBrightness(MenuBarIcon.image(look, .init(), dark: true)), 0.7)
    }

    @MainActor func testIconUpdatesWhenMenuBarLookChanges() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UI_TESTS"] == "1")
        let delegate = AppDelegate()
        delegate.model.config = Config()
        delegate.model.mouse = MouseInfo(charging: true)
        delegate.observeMenuBarIcon()
        let button = try XCTUnwrap(delegate.statusItem?.button)
        for (name, dark) in [(NSAppearance.Name.darkAqua, true), (.aqua, false), (.darkAqua, true)] {
            button.appearance = NSAppearance(named: name)
            RunLoop.main.run(until: .now + 0.3)
            XCTAssertEqual(try boltBrightness(button.image) > 0.6, dark)
        }
        delegate.model.config.iconVisibility = .never
        XCTAssertNil(delegate.statusItem)
    }

    @MainActor func testSettingsToolbarSwitchesPages() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UI_TESTS"] == "1")
        var config = Config()
        config.iconVisibility = .never
        let model = AppModel(config: config)
        model.link = .unifying
        model.status = .ready("Wireless Mouse MX Master 3", [:])
        let window = SettingsWindow(model: model)
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertEqual(toolbar.items.map(\.label), ["Buttons", "Mouse", "General", "About"])
        XCTAssertEqual(window.title, "Buttons")
        var heights: [CGFloat] = []
        model.config.iconVisibility = .specificMouse
        model.updateMice(["MX Master 3"])
        model.config.knownMice = ["MX Anywhere 3", "MX Master 3"]
        model.config.iconMice = ["MX Master 3"]
        defer { model.config = Config() }
        for item in toolbar.items {
            XCTAssertNotNil(item.image, item.label)
            _ = (item.target as? NSObject)?.perform(item.action, with: item)
            RunLoop.main.run(until: .now + 0.5)
            XCTAssertEqual(window.title, item.label)
            XCTAssertEqual(toolbar.selectedItemIdentifier, item.itemIdentifier)
            heights.append(window.frame.height)
            guard let path = ProcessInfo.processInfo.environment["SNAPSHOT"] else { continue }
            for (name, look) in [("Light", NSAppearance.Name.aqua), ("Dark", .darkAqua)] {
                window.appearance = NSAppearance(named: look)
                RunLoop.main.run(until: .now + 0.3)
                let frame = try XCTUnwrap(window.contentView?.superview)
                let rep = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "\(path)-Window-\(item.label)-\(name).png"))
            }
        }
        XCTAssertEqual(Set(heights).count, 4, "the window resizes to fit each page")
        window.close()
    }

    @MainActor func testMouseStaysPutWhenBoltAppears() throws {
        // Opacity of every pixel, at the menu bar's 2x scale.
        func pixels(_ look: MenuBarIcon.Look) throws -> (width: Int, height: Int, alpha: [[CGFloat]]) {
            let image = try XCTUnwrap(MenuBarIcon.image(look, .init()))
            let (width, height) = (Int((image.size.width * 2).rounded(.up)), Int((image.size.height * 2).rounded(.up)))
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = image.size
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(origin: .zero, size: image.size))
            return (width, height, (0..<height).map { y in (0..<width).map { rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0 } })
        }
        for level in [nil, BatteryLevel.low] {
            let plain = try pixels(.init(level: level)), charging = try pixels(.init(level: level, bolt: true))
            XCTAssertEqual(plain.width, charging.width)
            XCTAssertEqual(plain.height, charging.height)
            // The badge only touches the lower right, so the top third must match exactly.
            let top = plain.height / 3
            XCTAssertEqual(Array(plain.alpha.prefix(top)), Array(charging.alpha.prefix(top)))
            XCTAssertTrue(plain.alpha.prefix(top).joined().contains { $0 > 0.9 }, "something was drawn")
            XCTAssertNotEqual(plain.alpha, charging.alpha, "the bolt is there")
        }
    }

    @MainActor func testEachColorPulsesOnItsOwn() {
        var config = Config()
        config.iconColor = .always
        let mice: [BatteryLevel: MouseInfo] = [
            .good: .init(battery: 100), .low: .init(battery: 20), .critical: .init(battery: 5),
            .charging: .init(charging: true), .charged: .init(charging: true, fullyCharged: true),
        ]
        func pulsing(reduceMotion: Bool = false) -> Set<BatteryLevel> {
            Set(mice.filter { MenuBarIcon.pulses(config, $0.value, reduceMotion: reduceMotion) }.keys)
        }
        XCTAssertEqual(pulsing(), [], "off by default")
        for level in BatteryLevel.allCases {
            config.pulsing = [level]
            XCTAssertEqual(pulsing(), [level])
        }
        config.pulsing = Set(BatteryLevel.allCases)
        XCTAssertEqual(pulsing(), Set(BatteryLevel.allCases))
        XCTAssertEqual(pulsing(reduceMotion: true), [])
        config.chargingChangesColor = false
        XCTAssertFalse(MenuBarIcon.pulses(config, .init(battery: 5, charging: true), reduceMotion: false), "plugged in, so not urgent")
        config.iconColor = .standard
        XCTAssertEqual(pulsing(), [], "no color to pulse")
    }

    @MainActor func testPulseIsSmoothAndLoops() {
        let steps = MenuBarIcon.pulseOpacities
        XCTAssertEqual(steps[0], 1, accuracy: 0.001)
        XCTAssertEqual(steps.min()!, 0.55, accuracy: 0.01)
        for (now, next) in zip(steps, steps.dropFirst() + [steps[0]]) {
            XCTAssertLessThan(abs(now - next), 0.06, "no visible jumps, including where it repeats")
        }
    }

    func testEarlierPulseSettingsCarryOver() throws {
        var config = Config()
        for key in ["flash", "pulse"] {
            for (mode, levels) in [("never", []), ("veryLow", [.critical]), ("low", [.low, .critical])] as [(String, Set<BatteryLevel>)] {
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
                json.removeValue(forKey: "pulsing")
                json[key] = mode
                config.pulsing = levels
                XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json)), config)
            }
        }
    }

    @MainActor func testIconPulsesAndTimerStops() throws {
        guard ProcessInfo.processInfo.environment["UI_TESTS"] != nil else { throw XCTSkip("UI_TESTS not set") }
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion is on")
        _ = NSApplication.shared
        let delegate = AppDelegate()
        var config = Config()
        config.iconColor = .whenLow
        config.pulsing = [.low]
        delegate.model.config = config
        delegate.model.mouse = MouseInfo(battery: 20)
        delegate.observeMenuBarIcon()
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        let before = cpu()
        var opacities: [CGFloat] = []
        for _ in 0..<6 {
            RunLoop.main.run(until: .now + 0.5)
            opacities.append(try XCTUnwrap(delegate.statusItem?.button?.alphaValue))
        }
        print(String(format: "PULSE CPU %.2f%%", (cpu() - before) / 3 * 100))
        XCTAssertLessThan(opacities.min()!, 0.65, "dims")
        XCTAssertGreaterThanOrEqual(opacities.min()!, 0.55, "but not too much")
        delegate.model.mouse?.charging = true
        XCTAssertNil(delegate.pulseTimer, "plugging in stops it")
        XCTAssertEqual(delegate.statusItem?.button?.alphaValue, 1, "back to full strength")
        delegate.model.mouse?.charging = false
        XCTAssertNotNil(delegate.pulseTimer)
        delegate.model.config.iconVisibility = .never
        XCTAssertNil(delegate.pulseTimer, "no icon, no timer")
        delegate.model.config = Config()
    }

    func testCustomColors() throws {
        var config = Config()
        XCTAssertEqual(config.batteryColors[.charging], .systemBlue)
        config.batteryColors[.charging] = NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)
        XCTAssertTrue(config.batteryColors.isCustomized)
        XCTAssertEqual(config.batteryColors[.low], .systemYellow, "others keep the system color")
        let restored = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(restored, config)
        let color = restored.batteryColors[.charging]
        XCTAssertEqual([color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }, [255, 128, 0])
    }

    func testEarlierChargingStyleCarriesOver() throws {
        var config = Config()
        config.threshold = 150
        for (style, changesColor) in [("color", true), ("green", true), ("bolt", false), ("noChange", false)] {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
            XCTAssertNotNil(json.removeValue(forKey: "chargingChangesColor"))
            json["chargingStyle"] = style
            config.chargingChangesColor = changesColor
            XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json)), config)
        }
    }

    func testCustomBatteryThresholds() throws {
        var config = Config()
        config.batteryThresholds = .init(low: 60, critical: 25)
        func level(_ battery: Int) -> BatteryLevel { BatteryLevel(battery, config.batteryThresholds) }
        XCTAssertEqual([60, 59, 25, 24].map(level), [.good, .low, .low, .critical])
        XCTAssertEqual(config.batteryThresholds.lowRange, 30...95, "yellow can't drop to red")
        XCTAssertEqual(config.batteryThresholds.criticalRange, 5...55, "red can't reach yellow")
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config)), config)

        config.batteryThresholds = .init(low: 10, critical: 50) // damaged settings
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config)).batteryThresholds, .init())
    }

    func testDropdownsMatchTheMousesOwnLevels() throws {
        func colors(_ t: BatteryThresholds) -> [BatteryLevel] { [100, 50, 20, 5].map { BatteryLevel($0, t) } }
        // An earlier choice shows as what it already does, without being rewritten.
        var t = BatteryThresholds(low: 30, critical: 15)
        XCTAssertEqual([t.lowReading, t.criticalReading], [20, 5])
        XCTAssertEqual(t.lowReadings, [50, 20])
        XCTAssertEqual(t.criticalReadings, [5])

        t.lowReading = 50
        XCTAssertEqual(colors(t), [.good, .low, .low, .critical])
        XCTAssertEqual(t.criticalReadings, [20, 5])
        t.criticalReading = 20
        XCTAssertEqual(colors(t), [.good, .low, .critical, .critical])
        t.lowReading = 20
        XCTAssertEqual(colors(t), [.good, .good, .low, .critical], "very low makes room")

        // Whatever was saved, the dropdown has it as a choice, says what really happens, and stays valid.
        for low in stride(from: 10, through: 95, by: 5) {
            for critical in stride(from: 5, to: low, by: 5) {
                let saved = BatteryThresholds(low: low, critical: critical)
                XCTAssertTrue(saved.lowReadings.contains(saved.lowReading))
                XCTAssertTrue(saved.criticalReadings.contains(saved.criticalReading))
                for level in [100, 50, 20, 5] {
                    let shown: BatteryLevel = level <= saved.criticalReading ? .critical : level <= saved.lowReading ? .low : .good
                    XCTAssertEqual(BatteryLevel(level, saved), shown)
                }
                for choice in saved.lowReadings {
                    var changed = saved
                    changed.lowReading = choice
                    XCTAssertLessThan(changed.critical, changed.low)
                    XCTAssertEqual(changed.lowReading, choice)
                }
                for choice in saved.criticalReadings where choice != saved.criticalReading {
                    var changed = saved
                    changed.criticalReading = choice
                    XCTAssertLessThan(changed.critical, changed.low)
                }
            }
        }
    }

    /// A typo here would send people's money to someone else.
    @MainActor func testCoffeeLink() {
        XCTAssertEqual(AboutPage.coffee.absoluteString, "https://buymeacoffee.com/maxwellluong")
    }

    @MainActor func testMenuContentsAndIcon() throws {
        guard ProcessInfo.processInfo.environment["UI_TESTS"] != nil else { throw XCTSkip("UI_TESTS not set") }
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.model.config = Config()
        delegate.observeMenuBarIcon()
        XCTAssertEqual(delegate.statusItem?.button?.image?.isTemplate, true)
        delegate.model.config.iconColor = .always
        delegate.model.mouse = MouseInfo(wheel: .init(mode: .automatic(25), standard: 10), battery: 20)
        XCTAssertEqual(delegate.statusItem?.button?.image?.isTemplate, false)
        delegate.model.config.iconColor = .whenLow
        delegate.model.config.batteryThresholds = .init(low: 20, critical: 5)
        XCTAssertEqual(delegate.statusItem?.button?.image?.isTemplate, true, "20% is no longer low")

        let menu = try XCTUnwrap(delegate.statusItem?.menu)
        delegate.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty },
                       ["LogiMap", delegate.model.statusTitle, "Scroll Wheel", "Automatic", "Ratchet", "Free Spin", "Settings…", "Quit LogiMap"])
        XCTAssertEqual(menu.items.filter { $0.view != nil }.count, 2, "switch and mouse")
        XCTAssertEqual(["Automatic", "Ratchet", "Free Spin"].map { menu.item(withTitle: $0)?.state }, [.on, .off, .off])
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Ratchet"))
        XCTAssertEqual(delegate.model.config.wheel, .ratchet)
        delegate.menuNeedsUpdate(menu)
        XCTAssertEqual(["Automatic", "Ratchet", "Free Spin"].map { menu.item(withTitle: $0)?.state }, [.off, .on, .off])
        delegate.model.config = Config()
    }

    /// Opens the real menu for a moment to picture it next to the system's own rows.
    @MainActor func testMenuSnapshot() throws {
        guard let path = ProcessInfo.processInfo.environment["SNAPSHOT"] else { throw XCTSkip("SNAPSHOT not set") }
        _ = NSApplication.shared
        let delegate = AppDelegate()
        var config = Config()
        config.iconVisibility = .never
        delegate.model.config = config
        delegate.model.link = .unifying
        delegate.model.status = .ready("Wireless Mouse MX Master 3", [:])
        delegate.model.mouse = MouseInfo(wheel: .init(mode: .automatic(10), standard: 10), battery: 50, batteryIsCoarse: true)
        for (name, look, enabled) in [("Light", NSAppearance.Name.aqua, true), ("Dark", .darkAqua, true), ("Off", .aqua, false)] {
            delegate.model.config.enabled = enabled
            let menu = NSMenu()
            menu.appearance = NSAppearance(named: look)
            delegate.menuNeedsUpdate(menu)
            var picture: Data?
            // Using the Mac meanwhile can close the menu before it's pictured, so allow a few tries.
            for _ in 0..<4 where picture == nil {
                RunLoop.main.run(until: .now + 0.3) // let the previous menu finish closing
                let timer = Timer(timeInterval: 0.4, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        if let view = menu.items.first?.view?.window?.contentView,
                           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            picture = rep.representation(using: .png, properties: [:])
                        }
                        menu.cancelTrackingWithoutAnimation()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                menu.popUp(positioning: nil, at: NSPoint(x: 300, y: 600), in: nil)
                timer.invalidate()
            }
            // The track, just inside the switch's end that has no knob.
            let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(picture)))
            let scale = CGFloat(rep.pixelsWide) / rep.size.width, right = rep.pixelsWide - Int(14 * scale)
            var tinted = 0
            for x in (right - Int(44 * scale))..<right {
                for y in 0..<Int(40 * scale) {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.9,
                       max(c.redComponent, c.greenComponent, c.blueComponent) - min(c.redComponent, c.greenComponent, c.blueComponent) > 0.3 { tinted += 1 }
                }
            }
            if NSColor.controlAccentColor.usingColorSpace(.sRGB).map({ $0.saturationComponent > 0.4 }) == true {
                XCTAssertEqual(tinted > 100, enabled, "on and off must look different")
            }
            try XCTUnwrap(picture).write(to: URL(fileURLWithPath: "\(path)-RealMenu-\(name).png"))
        }
        delegate.model.config = Config()
    }

    func testIconVisibility() throws {
        var config = Config()
        func shown(_ mice: String...) -> Bool { config.showsIcon(connected: Set(mice)) }
        XCTAssertTrue(shown())
        config.iconVisibility = .anyMouse
        XCTAssertFalse(shown())
        XCTAssertTrue(shown("MX Anywhere 3"))
        config.iconVisibility = .specificMouse
        XCTAssertTrue(shown(), "stays until a mouse is chosen")
        config.iconMice = ["MX Master 3"]
        XCTAssertFalse(shown())
        XCTAssertFalse(shown("MX Anywhere 3"))
        XCTAssertTrue(shown("MX Anywhere 3", "MX Master 3"))
        config.iconMice = ["MX Master 3", "MX Anywhere 3"]
        XCTAssertTrue(shown("MX Anywhere 3"), "any of them is enough")
        XCTAssertTrue(shown("MX Master 3"))
        XCTAssertFalse(shown("MX Ergo"))
        XCTAssertFalse(shown())
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config)), config)
        config.iconVisibility = .never
        XCTAssertFalse(shown("MX Master 3"))

        // One earlier version allowed a single mouse.
        var single = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as? [String: Any])
        single.removeValue(forKey: "iconMice")
        single["iconMouse"] = "MX Master 3"
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: single)).iconMice, ["MX Master 3"])

        // Earlier versions had a switch.
        for (old, new) in [(true, IconVisibility.always), (false, .never)] {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as? [String: Any])
            json.removeValue(forKey: "iconVisibility")
            json["showMenuBarIcon"] = old
            XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json)).iconVisibility, new)
        }
    }

    @MainActor func testMiceOfTheSameModelAreSeparate() throws {
        let model = AppModel(config: Config())
        defer { model.config = Config() }
        let home = KnownMouse(unitID: "1A2B3C4D", name: "Wireless Mouse MX Master 3"), work = KnownMouse(unitID: "0102BEEF", name: "MX Master 3")
        model.config.iconVisibility = .specificMouse
        model.updateMice([home])
        XCTAssertEqual(model.config.iconMice, ["1A2B3C4D"])
        XCTAssertEqual(model.miceToChoose.map(\.label), ["MX Master 3"], "no ID needed for just one")
        model.updateMice([KnownMouse(unitID: "1A2B3C4D", name: "My mouse")])
        XCTAssertEqual(model.config.knownMice, [home], "the same mouse over Bluetooth, under another name")
        model.updateMice([home, work])
        XCTAssertEqual(model.miceToChoose.map(\.label), ["MX Master 3 (3C4D)", "MX Master 3 (BEEF)"])
        XCTAssertTrue(model.config.showsIcon(connected: [home.id]))
        XCTAssertFalse(model.config.showsIcon(connected: [work.id]))
        XCTAssertEqual(try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(model.config)), model.config)
    }

    @MainActor func testChoiceMadeByNameMovesToTheID() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as? [String: Any])
        json["iconVisibility"] = "specificMouse"
        json["knownMice"] = ["MX Master 3", "MX Ergo"]
        json["iconMice"] = nil
        json["iconMouse"] = "MX Master 3"
        let model = AppModel(config: try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json)))
        defer { model.config = Config() }
        XCTAssertEqual(model.config.knownMice, ["MX Master 3", "MX Ergo"])
        let mouse = KnownMouse(unitID: "1A2B3C4D", name: "Wireless Mouse MX Master 3")
        model.updateMice([mouse])
        XCTAssertEqual(model.config.knownMice, [mouse, "MX Ergo"])
        XCTAssertEqual(model.config.iconMice, ["1A2B3C4D"])
    }

    @MainActor func testForgettingAMouse() {
        let model = AppModel(config: Config())
        defer { model.config = Config() }
        let here = KnownMouse(unitID: "1A2B3C4D", name: "MX Master 3"), away = KnownMouse(unitID: "0102BEEF", name: "MX Master 3")
        model.config.iconVisibility = .specificMouse
        model.config.knownMice = [here, away]
        model.config.iconMice = [here.id, away.id]
        model.updateMice([here])
        model.forgetMouse(here.id)
        XCTAssertEqual(model.config.knownMice, [here, away], "a connected mouse would only come back")
        model.forgetMouse(away.id)
        XCTAssertEqual(model.config.knownMice, [here])
        XCTAssertEqual(model.config.iconMice, [here.id])
        XCTAssertEqual(model.miceToChoose.map(\.label), ["MX Master 3"], "no twin left to tell apart")
        model.updateMice([here, away])
        XCTAssertEqual(model.config.knownMice, [here, away], "found again")
        XCTAssertEqual(model.config.iconMice, [here.id], "but not turned on")
    }

    @MainActor func testFirstMouseSeenIsChosen() {
        let model = AppModel(config: Config())
        defer { model.config = Config() }
        model.updateMice(["MX Anywhere 3"])
        XCTAssertEqual(model.config.iconMice, [], "only matters for specific mice")
        model.config.knownMice = []
        model.config.iconVisibility = .specificMouse
        model.updateMice(["Wireless Mouse MX Master 3"])
        XCTAssertEqual(model.config.iconMice, ["MX Master 3"])
        model.updateMice(["MX Anywhere 3"])
        XCTAssertEqual(model.config.iconMice, ["MX Master 3"], "later mice have to be turned on")
        model.config.iconMice = []
        model.updateMice(["MX Master 3"])
        model.config.knownMice = ["MX Anywhere 2", "MX Ergo", "MX Master 3"]
        XCTAssertEqual(model.miceToChoose.map(\.label), ["MX Master 3", "MX Anywhere 2", "MX Ergo"], "connected first")
        XCTAssertEqual(model.miceToChoose.map(\.connected), [true, false, false])
        XCTAssertEqual(model.config.iconMice, [], "turning them off is respected")
    }

    @MainActor func testIconComesAndGoesWithTheMouse() throws {
        guard ProcessInfo.processInfo.environment["UI_TESTS"] != nil else { throw XCTSkip("UI_TESTS not set") }
        _ = NSApplication.shared
        let delegate = AppDelegate(), model = delegate.model
        defer { model.config = Config() }
        model.goneDelay = .milliseconds(300)
        model.config = Config()
        model.config.iconVisibility = .anyMouse
        delegate.observeMenuBarIcon()
        func wait(_ seconds: Double) { RunLoop.main.run(until: .now + seconds) }
        XCTAssertNil(delegate.statusItem)
        model.updateMice(["Wireless Mouse MX Master 3"])
        XCTAssertNotNil(delegate.statusItem, "appears at once")
        XCTAssertEqual(model.config.knownMice, ["MX Master 3"])
        model.updateMice([])
        wait(0.1)
        model.updateMice(["Wireless Mouse MX Master 3"])
        wait(0.5)
        XCTAssertNotNil(delegate.statusItem, "a brief dropout doesn't show")
        model.updateMice([])
        wait(0.1)
        XCTAssertNotNil(delegate.statusItem)
        wait(0.5)
        XCTAssertNil(delegate.statusItem)

        model.config.iconVisibility = .specificMouse
        model.config.iconMice = ["MX Master 3"]
        model.updateMice(["MX Anywhere 3"])
        XCTAssertNil(delegate.statusItem, "a different mouse")
        model.updateMice(["MX Anywhere 3", "MX Master 3"])
        XCTAssertNotNil(delegate.statusItem)
        model.updateMice(["MX Anywhere 3"])
        wait(0.5)
        XCTAssertNil(delegate.statusItem)
        XCTAssertEqual(Set(model.config.knownMice), ["MX Anywhere 3", "MX Master 3"])
        // Settings stay reachable without the icon.
        _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        try XCTUnwrap(NSApp.windows.first { $0 is SettingsWindow && $0.isVisible }).close()
    }

    @MainActor func testConnectionNames() {
        XCTAssertEqual(MouseMonitor.Link(product: 0xC52B, isReceiver: true), .unifying)
        XCTAssertEqual(MouseMonitor.Link(product: 0xC548, isReceiver: true), .bolt)
        XCTAssertEqual(MouseMonitor.Link(product: 0xC53F, isReceiver: true), .receiver)
        XCTAssertEqual(MouseMonitor.Link(product: 0xB023, isReceiver: false), .bluetooth)
    }

    func testDesktopMethodChoosesPermission() {
        var config = Config()
        XCTAssertEqual(config.desktopMethod, .direct)
        XCTAssertNil(Action.system(.nextDesktop).problem(.direct, accessibility: false))
        config.desktopMethod = .keyboard
        XCTAssertTrue(config.needsAccessibility)
        XCTAssertNotNil(Action.system(.nextDesktop).problem(.keyboard, accessibility: false))
        XCTAssertFalse(Action.system(.volumeUp).needsAccessibility(.keyboard))
    }

    func testSystemHotKeys() {
        let key = SystemHotKey(id: 79, keyCode: 123)
        XCTAssertEqual(key.resolve(in: [:])?.keyCode, 123)
        XCTAssertEqual(key.resolve(in: ["79": ["enabled": 1]])?.flags, 0x840000)
        XCTAssertNil(key.resolve(in: ["79": ["enabled": 0]]))
        let custom = ["79": ["enabled": 1, "value": ["parameters": [65535, 38, 0x100000], "type": "standard"]]]
        XCTAssertEqual(key.resolve(in: custom), KeyCombo(keyCode: 38, flags: 0x100000, label: ""))
    }

    func testSwipeNeedsSameHandMovementAtAnyDPI() {
        var config = Config(), router = GestureRouter()
        config.threshold = 100
        for (dpi, counts) in [(1000, 100), (2000, 200)] {
            _ = router.handle(.press(.thumb), config: config, dpi: dpi)
            _ = router.handle(.move(.thumb, dx: 0, dy: 0), config: config, dpi: dpi)
            XCTAssertNil(router.handle(.move(.thumb, dx: counts - 1, dy: 0), config: config, dpi: dpi))
            XCTAssertEqual(router.handle(.move(.thumb, dx: 1, dy: 0), config: config, dpi: dpi)?.gesture, .right)
        }
    }

    func testDefaultsNeedNoAccessibility() {
        var config = Config()
        XCTAssertFalse(config.needsAccessibility)
        config[.back][.up] = .system(.playPause)
        XCTAssertFalse(config.needsAccessibility, "button isn't customized")
        config[.back].customized = true
        XCTAssertTrue(config.needsAccessibility)
        config[.back] = ButtonMapping(customized: true, actions: ["click": .system(.volumeUp), "up": .openApp("/x"), "down": .shortcut(nil)])
        XCTAssertFalse(config.needsAccessibility)
    }

    @MainActor func testDesktopList() throws {
        let display: [String: Any] = [
            "Current Space": ["id64": 7],
            "Spaces": [["id64": 3, "type": 0], ["id64": 7, "type": 0], ["id64": 9, "type": 4, "pid": 123]],
        ]
        let (desktops, current) = try XCTUnwrap(Desktops.parse(display))
        XCTAssertEqual(current, 7)
        XCTAssertEqual(Desktops.neighbour(of: current, by: -1, in: desktops), .init(id: 3))
        XCTAssertEqual(Desktops.neighbour(of: current, by: 1, in: desktops), .init(id: 9, fullScreenApp: 123))
        XCTAssertNil(Desktops.neighbour(of: 9, by: 1, in: desktops))
        XCTAssertNil(Desktops.neighbour(of: 3, by: -1, in: desktops))
        XCTAssertTrue(Desktops.shared.isAvailable, "macOS removed a call desktop switching relies on")
        XCTAssertNotNil(Desktops.shared.desktopsUnderPointer())
    }

    /// Briefly shows windows: UI_TESTS=1 swift test --filter testSettingsWindow
    @MainActor func testSettingsWindowClosesAndReopens() throws {
        guard ProcessInfo.processInfo.environment["UI_TESTS"] != nil else { throw XCTSkip("UI_TESTS not set") }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        for _ in 0..<3 {
            _ = delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false)
            RunLoop.main.run(until: .now + 0.3)
            let window = try XCTUnwrap(app.windows.first { $0 is SettingsWindow && $0.isVisible })
            XCTAssertGreaterThan(window.frame.height, 300)
            window.performClose(nil)
            RunLoop.main.run(until: .now + 0.3)
            XCTAssertFalse(app.windows.contains { $0 is SettingsWindow && $0.isVisible })
        }
    }

    /// SNAPSHOT=/path/prefix swift test --filter testSnapshot
    @MainActor func testSnapshot() throws {
        guard let path = ProcessInfo.processInfo.environment["SNAPSHOT"] else { throw XCTSkip("SNAPSHOT not set") }
        var config = Config()
        config[.back].customized = true
        config[.back] = ButtonMapping(customized: true, actions: ["click": .system(.previousDesktop), "up": .openApp(nil)])
        config.iconVisibility = .never
        let model = AppModel(config: config)
        model.canListen = false
        model.canControl = false
        model.mouse = MouseInfo(dpi: .init(current: 1000, standard: 1000, range: 200...4000, step: 50),
                                wheel: .init(mode: .automatic(10), standard: 10), thumbWheelReversed: false, battery: 50, batteryIsCoarse: true)
        model.link = .unifying
        model.status = .ready("Wireless Mouse MX Master 3", [:])
        let icons = HStack(spacing: 14) {
            ForEach(BatteryLevel.allCases, id: \.self) { Image(nsImage: MenuBarIcon.image(.init(level: $0), .init())!) }
            Image(nsImage: MenuBarIcon.image(.init(level: nil, bolt: true), .init())!)
            Image(nsImage: MenuBarIcon.image(.init(level: .low, bolt: true), .init())!)
            Image(nsImage: MenuBarIcon.image(.init(level: .charging, bolt: true), .init())!)
            HStack {
                Image(nsImage: MenuBarIcon.image(.init(level: .low, bolt: true), .init(), dark: true)!)
                Image(nsImage: MenuBarIcon.image(.init(level: .charging, bolt: true), .init(), dark: true)!)
            }.padding(4).background(.black)
        }.padding(10)
        let preview = NSHostingView(rootView: VStack {
            MenuSwitch(model: model); MenuDevice(model: model); icons
            VStack { MenuSwitch(model: model); MenuDevice(model: model) }
                .background(Color(white: 0.15)).environment(\.colorScheme, .dark)
        })
        preview.frame.size = preview.fittingSize
        let header = try XCTUnwrap(preview.bitmapImageRepForCachingDisplay(in: preview.bounds))
        preview.cacheDisplay(in: preview.bounds, to: header)
        try XCTUnwrap(header.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "\(path)-Menu.png"))
        model.config.iconVisibility = .always
        let pages = SettingsView.Tab.allCases.map { ($0.rawValue, AnyView(SettingsView(model: model, tab: $0)), IconColorMode.standard) }
            + [("Icon", AnyView(IconSettings(model: model)), .standard), ("Icon-Color", AnyView(IconSettings(model: model)), .always)]
        for (name, page, iconColor) in pages { for look in [NSAppearance.Name.aqua, .darkAqua] {
            model.config.iconColor = iconColor
            let view = NSHostingView(rootView: page)
            let window = NSWindow(contentRect: .init(origin: .zero, size: view.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.appearance = NSAppearance(named: look)
            window.backgroundColor = .windowBackgroundColor
            RunLoop.main.run(until: .now + 0.4)
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "\(path)-\(name)\(look == .darkAqua ? "-Dark" : "").png"))
        } }
    }
}
