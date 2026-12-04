import CoreAudio
import AudioToolbox
import Foundation

/// Lowers whatever is playing (music, videos, calls…) while fn is held, then restores it.
/// macOS has no public per-app volume API, so this scales the default output device's volume.
enum AudioDucker {
    private static var saved: (device: String, volume: Float32, target: Float32)?
    /// The volume we last turned things down to, and what it was before. If at the next dictation the
    /// output is still sitting at that lowered level, the restore didn't stick (Bluetooth headsets switching
    /// profiles reset it) — so we must not take the lowered level as the new "original", or each dictation
    /// would compound: 50% → 10% → 2% → silence.
    private static var lastTarget: (device: String, volume: Float32)?
    private static var lastOriginal: Float32 = 0
    private static let keyDevice = "duckedDeviceUID"
    private static let keyVolume = "duckedVolume"
    private static let keyTarget = "duckedTarget"

    /// Turns the output down to `fraction` of its current level (e.g. 0.2 = 20%). Never during a call: lowering the
    /// output would take the other person's voice with it.
    static func duck(to fraction: Float) {
        guard saved == nil else { return }
        restorePending()
        if AudioProcesses.callInProgress() {
            Diagnostics.log("another app is in a call — leaving the output volume alone")
            return
        }
        guard let dev = defaultOutputDevice(), let uid = uid(of: dev), var vol = volume(of: dev) else { return }
        if let last = lastTarget, last.device == uid, abs(vol - last.volume) < 0.02 {
            Diagnostics.log("output still lowered from last dictation — restoring \(Int(lastOriginal * 100))% as the original")
            vol = lastOriginal
        }
        let target = max(0, min(1, vol * fraction))
        guard target < vol, setVolume(target, on: dev) else { return }
        saved = (uid, vol, target)
        lastTarget = (uid, target)
        lastOriginal = vol
        // Remember it on disk too: if NVoice dies mid-dictation, the next launch puts the volume back.
        NVoiceDefaults.store.set(uid, forKey: keyDevice)
        NVoiceDefaults.store.set(vol, forKey: keyVolume)
        NVoiceDefaults.store.set(target, forKey: keyTarget)
    }

    /// Puts the volume back to where it was before `duck`.
    static func restore() {
        guard let s = saved else { return }
        saved = nil
        guard let dev = device(uid: s.device), setVolume(s.volume, on: dev) else {
            // Headphones gone mid-dictation: kept on disk, put back when they're here again.
            Diagnostics.log("couldn't restore the output volume yet — the device isn't there")
            return
        }
        forget()
        // Make sure it sticks: re-apply if something (a headset profile switch) knocked it back down.
        for delay in [0.4, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard saved == nil, let dev = device(uid: s.device), let cur = volume(of: dev), cur < s.volume - 0.02 else { return }
                if setVolume(s.volume, on: dev) { Diagnostics.log("volume restore didn't stick — re-applied \(Int(s.volume * 100))%") }
            }
        }
    }

    /// Undoes a duck left behind by a crash or by headphones that disconnected. Only if the volume is still as low as
    /// we left it: one you've since turned up is yours.
    static func restorePending() {
        let d = NVoiceDefaults.store
        guard saved == nil, let uid = d.string(forKey: keyDevice), let dev = device(uid: uid), let cur = volume(of: dev) else { return }
        let original = d.float(forKey: keyVolume)
        if cur <= d.float(forKey: keyTarget) + 0.02, setVolume(original, on: dev) {
            Diagnostics.log("restored output volume left lowered earlier — \(Int(original * 100))%")
        }
        forget()
    }

    private static func forget() {
        [keyDevice, keyVolume, keyTarget].forEach(NVoiceDefaults.store.removeObject)
    }

    // MARK: CoreAudio

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return err == noErr && dev != kAudioObjectUnknown ? dev : nil
    }

    private static func uid(of dev: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, $0) }
        return err == noErr ? value?.takeRetainedValue() as String? : nil
    }

    private static func device(uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var name = uid as CFString
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &dev)
        }
        return err == noErr && dev != kAudioObjectUnknown ? dev : nil
    }

    private static var volumeAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func volume(of dev: AudioDeviceID) -> Float32? {
        var addr = volumeAddress
        guard AudioObjectHasProperty(dev, &addr) else { return nil }
        var vol = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &vol) == noErr ? vol : nil
    }

    @discardableResult
    private static func setVolume(_ v: Float32, on dev: AudioDeviceID) -> Bool {
        var addr = volumeAddress
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(dev, &addr),
              AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr, settable.boolValue else { return false }
        var vol = v
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol) == noErr
    }
}

/// Who is using audio right now.
enum AudioProcesses {
    struct Process: Equatable {
        var pid: pid_t
        var bundleID: String
        var input: Bool
        var output: Bool
    }

    /// Another app is both listening and playing: a call (Meet, Zoom, Teams, FaceTime, WhatsApp…). Audio routers
    /// do both all day, so they don't count.
    static func isCall(_ processes: [Process], me: pid_t) -> Bool {
        processes.contains { p in
            let id = p.bundleID.lowercased()
            return p.pid != me && p.input && p.output && !["bearisdriving", "backgroundmusic", "eqmac"].contains(where: id.contains)
        }
    }

    static func callInProgress() -> Bool { isCall(running(), me: getpid()) }

    static func running() -> [Process] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { id in
            var bundle: Unmanaged<CFString>?
            var a = address(kAudioProcessPropertyBundleID)
            var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            _ = withUnsafeMutablePointer(to: &bundle) { AudioObjectGetPropertyData(id, &a, 0, nil, &s, $0) }
            return Process(pid: number(id, kAudioProcessPropertyPID), bundleID: bundle?.takeRetainedValue() as String? ?? "",
                           input: number(id, kAudioProcessPropertyIsRunningInput) != 0,
                           output: number(id, kAudioProcessPropertyIsRunningOutput) != 0)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int32 {
        var a = address(selector)
        var value = Int32(0)
        var size = UInt32(MemoryLayout<Int32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr ? value : 0
    }
}
