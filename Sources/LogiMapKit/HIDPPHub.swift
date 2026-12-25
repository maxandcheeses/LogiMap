import Foundation

/// Routes HID++ traffic for one IOKit device: a Bluetooth mouse, or a receiver with six slots.
@MainActor
final class HIDPPHub {
    let sessions: [ButtonSession]
    let isReceiver: Bool
    private let send: ([UInt8]) throws -> Void
    /// Wireless product ID last seen in each slot, to notice a different device being paired.
    private var products: [UInt8: [UInt8]] = [:]

    init(isReceiver: Bool, name: String?, timeout: Duration = .seconds(2), retryDelay: Duration = .seconds(1),
         send: @escaping ([UInt8]) throws -> Void) {
        self.isReceiver = isReceiver
        self.send = send
        let indices = isReceiver ? Array(UInt8(1)...6) : [HIDPPClient.direct]
        sessions = indices.map {
            ButtonSession(client: HIDPPClient(deviceIndex: $0, timeout: timeout, send: send),
                          name: isReceiver ? nil : name, retryDelay: retryDelay)
        }
    }

    func start(_ buttons: [MouseButton: Bool], preferences: MousePreferences = .init()) {
        sessions.forEach { $0.preferences = preferences }
        // Ask the receiver to announce devices that wake up or connect (register 0x00, wireless bit).
        if isReceiver { try? send([0x10, 0xFF, 0x80, 0x00, 0x00, 0x01, 0x00]) }
        configure(buttons)
    }

    func configure(_ buttons: [MouseButton: Bool]) { sessions.forEach { $0.configure(buttons) } }
    func restore() { sessions.forEach { $0.restore() } }
    func close() { sessions.forEach { $0.close() } }

    func receive(_ report: [UInt8]) {
        guard report.count >= 7 else { return }
        guard isReceiver else {
            sessions[0].client.receive(report)
            return
        }
        guard let session = sessions.first(where: { $0.client.deviceIndex == report[1] }) else { return }
        switch (report[0], report[2]) {
        case (HIDPPClient.reportID, _):
            session.client.receive(report)
        case (0x10, 0x8F):
            session.client.receiveDeliveryError(report)
        case (0x10, 0x41): // connection notice: [.., protocol, flags, product low, product high]
            let product = Array(report[5...6])
            let known = products.updateValue(product, forKey: report[1])
            session.linkChanged(up: report[4] & 0x40 == 0, sameDevice: known == nil || known == product)
        case (0x10, 0x40): // unpaired
            session.linkChanged(up: false, sameDevice: false)
        default:
            break
        }
    }
}
