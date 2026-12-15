import AudioToolbox
import CoreAudio
import Foundation

/// Temporarily mutes macOS default output audio while Vox is recording,
/// then restores the exact prior mute/volume state on stop or cancel.
public final class SystemAudioMuter: @unchecked Sendable {
    private enum SavedState {
        case muted(deviceId: AudioDeviceID)
        case volume(deviceId: AudioDeviceID, previousVolume: Float32)
    }

    private let lock = NSLock()
    private var saved: SavedState?

    public init() {}

    public func muteIfNeeded() {
        lock.withLock {
            guard saved == nil else { return }
            guard let deviceId = defaultOutputDevice() else { return }

            // Prefer hardware mute if supported on master element
            if let wasMuted = getMute(deviceId: deviceId) {
                if !wasMuted, setMute(deviceId: deviceId, muted: true) {
                    saved = .muted(deviceId: deviceId)
                }
                return
            }

            // Fallback: virtual main volume (e.g. some Bluetooth headsets)
            if let prevVol = getVolume(deviceId: deviceId), prevVol > 0.001 {
                if setVolume(deviceId: deviceId, volume: 0.0) {
                    saved = .volume(deviceId: deviceId, previousVolume: prevVol)
                }
            }
        }
    }

    public func restore() {
        lock.withLock {
            guard let state = saved else { return }
            saved = nil
            switch state {
            case .muted(let deviceId):
                _ = setMute(deviceId: deviceId, muted: false)
            case .volume(let deviceId, let prev):
                _ = setVolume(deviceId: deviceId, volume: prev)
            }
        }
    }

    private func defaultOutputDevice() -> AudioDeviceID? {
        var deviceId = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceId
        )
        guard status == noErr, deviceId != kAudioObjectUnknown else { return nil }
        return deviceId
    }

    private func getMute(deviceId: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceId, &address) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceId, &address, 0, nil, &size, &muted)
        guard status == noErr else { return nil }
        return muted != 0
    }

    private func setMute(deviceId: AudioDeviceID, muted: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceId, &address, &settable) == noErr, settable.boolValue else {
            return false
        }
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(deviceId, &address, 0, nil, size, &value) == noErr
    }

    private func getVolume(deviceId: AudioDeviceID) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceId, &address) else { return nil }
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(deviceId, &address, 0, nil, &size, &volume)
        guard status == noErr else { return nil }
        return volume
    }

    private func setVolume(deviceId: AudioDeviceID, volume: Float32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceId, &address, &settable) == noErr, settable.boolValue else {
            return false
        }
        var v = volume
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceId, &address, 0, nil, size, &v) == noErr
    }
}
