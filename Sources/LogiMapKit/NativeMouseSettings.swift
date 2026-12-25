import Foundation
import IOKit.hidsystem

/// The macOS mouse settings that take effect immediately when changed from another app.
/// Each write updates both the running system and the preference System Settings shows.
/// Pointer acceleration is left out: macOS ignored every outside change we tried.
struct NativeMouseSettings: Equatable {
    var tracking: Double
    var scrolling: Double
    var naturalScrolling: Bool
    /// Longest gap between the clicks of a double-click, in seconds. Running apps may cache it.
    var doubleClick: Double

    static let trackingStops = [0, 0.125, 0.5, 0.6875, 0.875, 1, 1.5, 2, 2.5, 3]
    static let scrollingStops = [0, 0.125, 0.3125, 0.5, 0.75, 1, 1.7]

    static let doubleClickStops = [2, 1.5, 1, 0.7, 0.5, 0.35, 0.25, 0.15] // slow to fast

    static func read() -> NativeMouseSettings {
        NativeMouseSettings(
            tracking: live(trackingKey) ?? preference(trackingPreference) ?? 0.6875,
            scrolling: live(scrollingKey) ?? preference(scrollingPreference) ?? 0.3125,
            naturalScrolling: getNatural?() ?? true,
            doubleClick: liveDoubleClick ?? preference(doubleClickPreference) ?? 0.5)
    }

    /// Writes only what differs, so untouched settings keep following the macOS default.
    static func apply(_ new: NativeMouseSettings, replacing old: NativeMouseSettings) {
        if new.tracking != old.tracking { set(new.tracking, trackingKey, trackingPreference) }
        if new.scrolling != old.scrolling { set(new.scrolling, scrollingKey, scrollingPreference) }
        if new.doubleClick != old.doubleClick {
            var nanoseconds = UInt64(new.doubleClick * 1e9)
            IOHIDSetParameter(eventStatus, clickTimeKey, &nanoseconds, IOByteCount(MemoryLayout<UInt64>.size))
            save(new.doubleClick as CFNumber, doubleClickPreference)
        }
        if new.naturalScrolling != old.naturalScrolling {
            setNatural?(new.naturalScrolling)
            save(new.naturalScrolling as CFBoolean, naturalPreference)
            DistributedNotificationCenter.default().post(name: .init("SwipeScrollDirectionDidChangeNotification"), object: nil)
        }
    }

    private static let trackingKey = "HIDMouseAcceleration", trackingPreference = "com.apple.mouse.scaling"
    private static let scrollingKey = "HIDMouseScrollAcceleration", scrollingPreference = "com.apple.scrollwheel.scaling"
    private static let naturalPreference = "com.apple.swipescrolldirection"

    private static let doubleClickPreference = "com.apple.mouse.doubleClickThreshold"
    private static let clickTimeKey = "HIDClickTime" as CFString
    private static let eventStatus = NXOpenEventStatus()

    private static var liveDoubleClick: Double? {
        var nanoseconds: UInt64 = 0, size: IOByteCount = 0
        let result = IOHIDGetParameter(eventStatus, clickTimeKey, IOByteCount(MemoryLayout<UInt64>.size), &nanoseconds, &size)
        return result == KERN_SUCCESS && nanoseconds > 0 ? Double(nanoseconds) / 1e9 : nil
    }

    private static let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    private static let paneSupport = dlopen(
        "/System/Library/PrivateFrameworks/PreferencePanesSupport.framework/PreferencePanesSupport", RTLD_LAZY)
    private static let getNatural = paneSupport.flatMap { dlsym($0, "swipeScrollDirection") }
        .map { unsafeBitCast($0, to: (@convention(c) () -> Bool).self) }
    private static let setNatural = paneSupport.flatMap { dlsym($0, "setSwipeScrollDirection") }
        .map { unsafeBitCast($0, to: (@convention(c) (Bool) -> Void).self) }

    /// Live values are 16.16 fixed point.
    private static func live(_ key: String) -> Double? {
        (IOHIDEventSystemClientCopyProperty(client, key as CFString) as? NSNumber).map { $0.doubleValue / 65536 }
    }

    private static func preference(_ key: String) -> Double? {
        (CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser,
                                kCFPreferencesAnyHost) as? NSNumber)?.doubleValue
    }

    private static func set(_ value: Double, _ key: String, _ preference: String) {
        IOHIDEventSystemClientSetProperty(client, key as CFString, Int(value * 65536) as CFNumber)
        save(value as CFNumber, preference)
    }

    private static func save(_ value: CFPropertyList, _ key: String) {
        CFPreferencesSetValue(key as CFString, value, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}
