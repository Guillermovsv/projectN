import AVFoundation
import CoreAudio

/// Records from one CoreAudio device, and only that device.
///
/// AVAudioEngine can't do this: touching its `inputNode` opens an aggregate of the *default* devices, which puts a
/// Bluetooth headset in call mode (16 kHz mono) at once, and `setDeviceID` on it silently keeps recording from the
/// headset. An IOProc on the chosen device never opens anything else.
final class MicCapture {
    typealias Handler = (AVAudioPCMBuffer, AVAudioTime) -> Void
    /// Frames per delivered buffer (~47 per second at 48 kHz).
    private static let chunkFrames: AVAudioFrameCount = 1024

    let deviceID: AudioDeviceID
    /// Mono Float32 at the device's sample rate (the first channel of a multichannel mic).
    let format: AVAudioFormat

    private let queue = DispatchQueue(label: "dev.projectn.nvoice.mic", qos: .userInteractive)
    private let lock = NSLock()
    private var proc: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    private static let watched = [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate]

    init?(deviceID: AudioDeviceID) {
        var addr = Self.address(kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &asbd) == noErr, asbd.mSampleRate > 0,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32,
              let format = AVAudioFormat(standardFormatWithSampleRate: asbd.mSampleRate, channels: 1) else { return nil }
        self.deviceID = deviceID
        self.format = format
    }

    deinit { stop() }

    /// `onChange` (main queue): the device went away or changed its format while recording.
    func start(handler: @escaping Handler, onChange: @escaping () -> Void) throws {
        stop()
        var chunk: AVAudioPCMBuffer?
        var chunkHostTime: UInt64 = 0
        let format = format
        var id: AudioDeviceIOProcID?
        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&id, deviceID, queue) { _, input, inputTime, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = list.first, first.mNumberChannels > 0,
                  let data = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            let stride = Int(first.mNumberChannels)
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * stride)
            var done = 0
            while done < frames {
                if chunk == nil {
                    chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunkFrames)
                    chunkHostTime = inputTime.pointee.mHostTime
                        + AVAudioTime.hostTime(forSeconds: Double(done) / format.sampleRate)
                }
                guard let buffer = chunk, let out = buffer.floatChannelData?[0] else { return }
                let filled = Int(buffer.frameLength)
                let n = min(frames - done, Int(Self.chunkFrames) - filled)
                for i in 0..<n { out[filled + i] = data[(done + i) * stride] }
                buffer.frameLength = AVAudioFrameCount(filled + n)
                done += n
                if buffer.frameLength == Self.chunkFrames {
                    handler(buffer, AVAudioTime(hostTime: chunkHostTime))
                    chunk = nil
                }
            }
        })
        guard let id else { throw TranscriberError.micUnavailable("no input") }
        let status = AudioDeviceStart(deviceID, id)
        if status != noErr {
            AudioDeviceDestroyIOProcID(deviceID, id)
            try Self.check(status)
        }
        let listener: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        for selector in Self.watched {
            var addr = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(deviceID, &addr, .main, listener)
        }
        lock.withLock { proc = id; self.listener = listener }
    }

    /// Releases the mic. Safe to call twice and from any thread.
    func stop() {
        let (id, listener) = lock.withLock { () -> (AudioDeviceIOProcID?, AudioObjectPropertyListenerBlock?) in
            defer { proc = nil; self.listener = nil }
            return (proc, self.listener)
        }
        if let listener {
            for selector in Self.watched {
                var addr = Self.address(selector)
                AudioObjectRemovePropertyListenerBlock(deviceID, &addr, .main, listener)
            }
        }
        if let id {
            AudioDeviceStop(deviceID, id)
            AudioDeviceDestroyIOProcID(deviceID, id)
        }
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
