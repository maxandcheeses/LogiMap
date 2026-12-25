import Foundation

/// Turns press / move / release into at most one gesture per press.
/// Swipes fire as soon as the threshold is crossed; clicks fire on release.
public struct GestureRecognizer {
    public var threshold: Double
    private var x = 0.0, y = 0.0
    private var pressed = false, fired = false, sawMovement = false

    public init(threshold: Double) { self.threshold = threshold }

    public mutating func press() {
        (x, y, pressed, fired, sawMovement) = (0, 0, true, false, false)
    }

    public mutating func move(dx: Int, dy: Int) -> Gesture? {
        guard pressed, !fired else { return nil }
        // Some MX Master firmware sends a bogus first report after a press.
        guard sawMovement else { sawMovement = true; return nil }
        x += Double(dx)
        y += Double(dy)
        guard max(abs(x), abs(y)) >= threshold else { return nil }
        fired = true
        if abs(x) >= abs(y) { return x < 0 ? .left : .right }
        return y < 0 ? .up : .down
    }

    public mutating func release() -> Gesture? {
        defer { pressed = false }
        return pressed && !fired ? .click : nil
    }
}

/// Runs one recognizer per held button.
struct GestureRouter {
    private var held: [MouseButton: GestureRecognizer] = [:]

    mutating func handle(_ event: ButtonSession.Event, config: Config, dpi: Int = 1000) -> (button: MouseButton, gesture: Gesture)? {
        let button: MouseButton
        let gesture: Gesture?
        switch event {
        case .press(let pressed):
            button = pressed
            if config[button].hasSwipes {
                var recognizer = GestureRecognizer(threshold: config.threshold * Double(dpi) / 1000) // same hand movement at any DPI
                recognizer.press()
                held[button] = recognizer
                gesture = nil
            } else {
                gesture = .click // nothing to wait for, so respond immediately
            }
        case .move(let moved, let dx, let dy):
            button = moved
            gesture = held[button]?.move(dx: dx, dy: dy)
        case .release(let released):
            button = released
            gesture = held[button]?.release()
            held[button] = nil
        }
        return gesture.map { (button, $0) }
    }

    mutating func cancel() { held.removeAll() }
}
