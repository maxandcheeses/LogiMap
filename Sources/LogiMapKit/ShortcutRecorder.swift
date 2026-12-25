import AppKit
import SwiftUI

struct ShortcutRecorder: View {
    @Binding var combo: KeyCombo?
    @State private var monitor: Any?

    var body: some View {
        Button(monitor != nil ? "Type shortcut…" : combo?.label ?? "Record…") {
            monitor == nil ? start() : stop()
        }
        .help("Click, then press a key combination. Press Esc to cancel.")
        .onDisappear(perform: stop)
    }

    private func start() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let combo = KeyCombo(event: event)
            let isPlainEscape = event.keyCode == 53 && !combo.hasModifiers
            if !isPlainEscape { self.combo = combo }
            stop()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

extension KeyCombo {
    private static let named: [UInt16: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 76: "⌤", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
    ]

    init(event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.control, .option, .shift, .command, .function])
        var label = ""
        if modifiers.contains(.control) { label += "⌃" }
        if modifiers.contains(.option) { label += "⌥" }
        if modifiers.contains(.shift) { label += "⇧" }
        if modifiers.contains(.command) { label += "⌘" }
        label += Self.named[event.keyCode]
            ?? event.characters(byApplyingModifiers: [])?.uppercased()
            ?? "Key \(event.keyCode)"
        self.init(keyCode: event.keyCode, flags: UInt64(modifiers.rawValue), label: label)
    }

    var hasModifiers: Bool {
        !CGEventFlags(rawValue: flags).isDisjoint(with: [.maskControl, .maskAlternate, .maskShift, .maskCommand])
    }
}
