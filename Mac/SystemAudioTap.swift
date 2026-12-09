// SystemAudioTap.swift — capture this Mac's system audio with a Core Audio
// process tap (macOS 14.2+), optionally muting it on the Mac while it plays
// on the device. Fork addition ("Sound plays on: Mac / Both / Device").
//
// Why a tap instead of ScreenCaptureKit's `capturesAudio`: SCK can only copy
// the sound (it keeps playing on the Mac) and its audio setting is fixed when
// the stream is created, so changing it means restarting capture — the
// virtual display flickers and windows move. A tap can mute the Mac while it
// captures (`muteBehavior`), and it starts and stops on its own, so the
// setting changes live.
//
// Shape (Apple's documented recipe, also insidegui/AudioCap): a global stereo
// tap of every process except ours → a private aggregate device that holds
// the tap and is clocked by the default output device → an IOProc delivering
// float PCM on the caller's queue.

import AVFoundation
import CoreAudio
import Foundation

/// Where the Mac's sound plays while a device is connected.
enum AudioOutput: String, CaseIterable {
    case mac      // nothing captured (upstream behaviour)
    case both     // copied to the device, keeps playing on the Mac
    case device   // played on the device only, muted on the Mac

    static let defaultsKey = "audioOutput"

    /// Current setting. The upstream PR stored an on/off `audioEnabled`;
    /// on means "copy to the device", i.e. `.both`.
    static var current: AudioOutput {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: defaultsKey), let value = AudioOutput(rawValue: raw) {
            return value
        }
        return defaults.bool(forKey: "audioEnabled") ? .both : .mac
    }

    var label: String {
        switch self {
        case .mac: "Mac"
        case .both: "Both"
        case .device: "Device"
        }
    }
}

final class SystemAudioTap {
    /// Process taps arrived in macOS 14.2.
    static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    let mutesMac: Bool
    private let queue: DispatchQueue
    private let onPCM: (AVAudioPCMBuffer) -> Void
    /// Called on `queue` when the tap dies on its own (a rebuild after an
    /// output-device change failed), so the owner can drop it and retry.
    var onFailure: (() -> Void)?
    /// The HAL's I/O cycles run here, never on `queue`: `queue` also stops and
    /// destroys the device, and the encoder must stay off the I/O path.
    private let ioQueue = DispatchQueue(label: "sender.audio.tap-io", qos: .userInteractive)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var running = false
    /// On `queue`: false once stopped or after a failed rebuild.
    var isRunning: Bool { running }

    /// `onPCM` runs on `queue` with a buffer valid only for the call.
    init(mutesMac: Bool, queue: DispatchQueue, onPCM: @escaping (AVAudioPCMBuffer) -> Void) {
        self.mutesMac = mutesMac
        self.queue = queue
        self.onPCM = onPCM
    }

    deinit { stop() }

    /// On `queue`. Returns false (and logs) if any step fails; nothing is
    /// left behind in that case, so the Mac is never left muted.
    @discardableResult
    func start() -> Bool {
        guard !running else { return true }
        guard #available(macOS 14.2, *) else { return false }
        if build() {
            running = true
            watchDefaultOutput()
            Log.info("audio tap: started (\(mutesMac ? "device only, Mac muted" : "Mac + device"))"
                     + " \(tapFormat.map { "\(Int($0.sampleRate))Hz \($0.channelCount)ch" } ?? "?")")
            return true
        }
        teardown()
        return false
    }

    /// On `queue`. Idempotent; unmutes the Mac.
    func stop() {
        if let listener = defaultOutputListener {
            var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                   &address, queue, listener)
            defaultOutputListener = nil
        }
        let wasRunning = running
        running = false
        teardown()
        if wasRunning { Log.info("audio tap: stopped") }
    }

    // MARK: - Build / teardown

    @available(macOS 14.2, *)
    private func build() -> Bool {
        let excluded = Self.ownProcessObject().map { [$0] } ?? []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.name = "Extra Screen audio"
        description.isPrivate = true
        // Muted only while our IOProc reads it: if this app dies, the tap
        // dies with it and the Mac's sound comes back on its own.
        description.muteBehavior = mutesMac ? .mutedWhenTapped : .unmuted
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { return fail("create tap", status) }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = Self.address(kAudioTapPropertyFormat)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            return fail("tap format", status)
        }
        tapFormat = format
        // The encoder wants deinterleaved float; a tap may deliver interleaved.
        // Owned by the IOProc block below (used only on ioQueue).
        var converter: AVAudioConverter?
        if format.commonFormat != .pcmFormatFloat32 || format.isInterleaved {
            guard let standard = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate,
                                               channels: format.channelCount),
                  let conv = AVAudioConverter(from: format, to: standard) else {
                return fail("converter", -1)
            }
            converter = conv
        }

        guard let outputUID = Self.defaultOutputDeviceUID() else { return fail("default output", -1) }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Extra Screen audio tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { return fail("create aggregate device", status) }

        let deliverQueue = queue
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) {
            [weak self] _, inputData, _, _, _ in
            // Copy out now (the buffers live only for this call), encode later.
            guard let pcm = Self.ownedCopy(of: inputData, format: format, converter: converter) else { return }
            deliverQueue.async { [weak self] in
                guard let self, self.running else { return }
                self.emitInSlices(pcm)
            }
        }
        guard status == noErr, procID != nil else { return fail("create IOProc", status) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { return fail("start", status) }
        return true
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func fail(_ step: String, _ status: OSStatus) -> Bool {
        Log.info("audio tap: \(step) failed (\(status))"
                 + (step == "create tap" ? " — allow system audio recording in System Settings › Privacy" : ""))
        return false
    }

    /// The aggregate is clocked by the output device it was built with; when
    /// the user switches output (headphones, AirPods), rebuild on the new one.
    private func watchDefaultOutput() {
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.running else { return }
            Log.info("audio tap: default output changed — rebuilding")
            self.teardown()
            if #available(macOS 14.2, *), self.build() { return }
            self.teardown()
            self.running = false
            Log.info("audio tap: rebuild failed — Mac sound back")
            self.onFailure?()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                               &address, queue, listener) == noErr {
            defaultOutputListener = listener
        }
    }

    // MARK: - IOProc

    /// On ioQueue: an owned, deinterleaved-float copy of the tap's audio.
    ///
    /// The aggregate also holds the output device; if that device has inputs
    /// (a USB headset), its buffers come first in the list and the tap's are
    /// appended after them — so take the tap's buffers from the END.
    private static func ownedCopy(of inputData: UnsafePointer<AudioBufferList>,
                                  format: AVAudioFormat,
                                  converter: AVAudioConverter?) -> AVAudioPCMBuffer? {
        let all = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        let needed = format.isInterleaved ? 1 : Int(format.channelCount)
        guard all.count >= needed, needed > 0 else { return nil }
        let list = AudioBufferList.allocate(maximumBuffers: needed)
        defer { free(list.unsafeMutablePointer) }
        for i in 0..<needed { list[i] = all[all.count - needed + i] }
        guard let wrapped = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer),
              wrapped.frameLength > 0 else { return nil }
        let outFormat = converter?.outputFormat ?? format
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: wrapped.frameLength)
        else { return nil }
        if let converter {
            do { try converter.convert(to: out, from: wrapped) } catch { return nil }
        } else {
            guard let src = wrapped.floatChannelData, let dst = out.floatChannelData else { return nil }
            out.frameLength = wrapped.frameLength
            for ch in 0..<Int(format.channelCount) {
                dst[ch].update(from: src[ch], count: Int(wrapped.frameLength))
            }
        }
        return out
    }

    /// AudioEncoder emits at most one 1024-sample AAC frame per call and
    /// carries the rest, so chunks above 1024 would let its backlog (= delay)
    /// grow without bound. Slices of ≤ 1024 keep the carry under one frame.
    /// `pcm` is deinterleaved float here (the converter guarantees it).
    private func emitInSlices(_ pcm: AVAudioPCMBuffer) {
        let slice: AVAudioFrameCount = 1024
        guard pcm.frameLength > slice, let src = pcm.floatChannelData else {
            onPCM(pcm)
            return
        }
        let channels = Int(pcm.format.channelCount)
        var offset: AVAudioFrameCount = 0
        while offset < pcm.frameLength {
            let count = min(slice, pcm.frameLength - offset)
            guard let part = AVAudioPCMBuffer(pcmFormat: pcm.format, frameCapacity: count),
                  let dst = part.floatChannelData else { return }
            part.frameLength = count
            for channel in 0..<channels {
                dst[channel].update(from: src[channel].advanced(by: Int(offset)), count: Int(count))
            }
            onPCM(part)
            offset += count
        }
    }

    // MARK: - Core Audio helpers

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func ownProcessObject() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputDeviceUID() -> String? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                         0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address = Self.address(kAudioDevicePropertyDeviceUID)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr,
              let uid else { return nil }
        return uid.takeRetainedValue() as String
    }
}
