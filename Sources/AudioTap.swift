import Foundation
import CoreAudio
import AudioToolbox

/// Captures everything the Mac is playing using a Core Audio process tap (macOS 14.2+).
/// No virtual audio driver needed. The first start triggers the system "audio recording" permission prompt.
final class AudioTap {
    enum TapError: LocalizedError {
        case osStatus(String, OSStatus)
        var errorDescription: String? {
            switch self { case let .osStatus(what, s): return "\(what) failed (\(s))" }
        }
    }

    /// Called on the audio queue with mono float samples.
    var onSamples: ((UnsafeBufferPointer<Float>, Double) -> Void)?
    /// Called on the main queue when the tap could not be rebuilt after an output device change.
    var onRestartFailed: ((Error) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "keybeat.audio", qos: .userInteractive)
    private var mono = [Float](repeating: 0, count: 8192)
    private(set) var sampleRate: Double = 48_000
    private(set) var isRunning = false

    private var outputListener: AudioObjectPropertyListenerBlock?

    func start() throws {
        guard !isRunning else { return }

        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        desc.name = "KeyBeat"

        var status = AudioHardwareCreateProcessTap(desc, &tapID)
        guard status == noErr else { throw TapError.osStatus("Creating audio tap", status) }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        if status == noErr, asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }

        let outputUID = try Self.defaultOutputUID()
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "KeyBeat Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggregateID)
        guard status == noErr else { stop(); throw TapError.osStatus("Creating aggregate device", status) }

        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            self?.handle(input)
        }
        guard status == noErr else { stop(); throw TapError.osStatus("Creating IO proc", status) }

        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { stop(); throw TapError.osStatus("Starting audio", status) }

        isRunning = true
        watchOutputChanges()
    }

    func stop() {
        if let listener = outputListener {
            var addr = Self.defaultOutputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, listener)
            outputListener = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        isRunning = false
    }

    /// Rebuild the tap when you switch speakers/headphones so it keeps following your audio.
    private func watchOutputChanges() {
        var addr = Self.defaultOutputAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            klog("output device changed, restarting tap")
            self.stop()
            do {
                try self.start()
            } catch {
                klog("ERROR audio tap did not restart after the output device changed: \(error.localizedDescription)")
                self.onRestartFailed?(error)
            }
        }
        outputListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, listener)
    }

    private func handle(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, first.mDataByteSize > 0 else { return }

        if list.count == 1 {
            // Interleaved
            let channels = max(Int(first.mNumberChannels), 1)
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            guard let data = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            ensureCapacity(frames)
            for f in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += data[f * channels + c] }
                mono[f] = sum / Float(channels)
            }
            emit(frames)
        } else {
            // Non-interleaved: one buffer per channel
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            ensureCapacity(frames)
            for f in 0..<frames { mono[f] = 0 }
            for buf in list {
                guard let data = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for f in 0..<frames { mono[f] += data[f] }
            }
            let scale = 1 / Float(list.count)
            for f in 0..<frames { mono[f] *= scale }
            emit(frames)
        }
    }

    private func ensureCapacity(_ frames: Int) {
        if mono.count < frames { mono = [Float](repeating: 0, count: frames) }
    }

    private func emit(_ frames: Int) {
        mono.withUnsafeBufferPointer { ptr in
            onSamples?(UnsafeBufferPointer(rebasing: ptr[0..<frames]), sampleRate)
        }
    }

    private static var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func defaultOutputUID() throws -> String {
        var addr = defaultOutputAddress
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device)
        guard status == noErr else { throw TapError.osStatus("Finding output device", status) }

        addr.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let uid else { throw TapError.osStatus("Reading output device UID", status) }
        return uid.takeRetainedValue() as String
    }
}
