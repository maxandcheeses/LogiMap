import AudioToolbox

/// Default output volume through CoreAudio. Outputs without a volume control are left alone.
enum SystemVolume {
    static func change(by step: Float) {
        guard let device, let volume: Float = read(volumeAddress, device) else { return }
        write(min(max(volume + step, 0), 1), volumeAddress, device)
        if step > 0 { write(UInt32(0), muteAddress, device) }
    }

    static func toggleMute() {
        guard let device, let muted: UInt32 = read(muteAddress, device) else { return }
        write(UInt32(muted == 0 ? 1 : 0), muteAddress, device)
    }

    private static let volumeAddress = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    private static let muteAddress = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)

    private static var device: AudioObjectID? {
        read(address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal), AudioObjectID(kAudioObjectSystemObject))
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T: BitwiseCopyable & ExpressibleByIntegerLiteral>(_ address: AudioObjectPropertyAddress, _ object: AudioObjectID) -> T? {
        var address = address, value: T = 0, size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func write<T: BitwiseCopyable>(_ value: T, _ address: AudioObjectPropertyAddress, _ object: AudioObjectID) {
        var address = address, value = value
        AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }
}
