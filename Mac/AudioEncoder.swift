import AVFoundation
import Foundation

/// PCM → AAC-LC for the audio channel, kept out of MacSender so the sender
/// stays about streaming and this stays about codecs.
///
/// ScreenCaptureKit hands us system audio as PCM; this converts it to AAC-LC
/// at a fixed bitrate. Audio is ~1% of video's bandwidth, so there is nothing
/// to gain from adapting it to the quality setting the way the video encoder
/// does — a fixed rate is one less thing to get wrong.
final class AudioEncoder {

    /// AAC-LC, 128 kbps stereo. Comfortably transparent for desktop audio and
    /// hardware-decodable on every receiver we target.
    private static let bitRate = 128_000

    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    /// AAC's AudioSpecificConfig (the "magic cookie"). The decoder cannot start
    /// without it, and a receiver may connect mid-stream, so it is re-sent
    /// whenever the format changes rather than once at startup.
    private(set) var configData: Data?
    private var needsConfigFlag = true

    var sampleRate: Int { Int(outputFormat?.sampleRate ?? 0) }
    var channels: Int { Int(outputFormat?.channelCount ?? 0) }

    /// Build (or rebuild) the converter for `format`. Returns false if the
    /// format cannot be encoded, in which case the caller drops audio rather
    /// than sending something no receiver can read.
    @discardableResult
    func prepare(for format: AVAudioFormat) -> Bool {
        if let sourceFormat, sourceFormat == format, converter != nil { return true }
        // Staging (`append`/`copy`) works on float samples only.
        guard format.commonFormat == .pcmFormatFloat32 else {
            Log.info("audio: unsupported PCM format \(format) — audio disabled")
            self.converter = nil
            return false
        }

        var description = AudioStreamBasicDescription(
            mSampleRate: format.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,      // AAC-LC's fixed frame size
            mBytesPerFrame: 0,
            mChannelsPerFrame: format.channelCount,
            mBitsPerChannel: 0,
            mReserved: 0)

        guard let output = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: format, to: output) else {
            Log.info("audio: no AAC converter for \(format.sampleRate)Hz \(format.channelCount)ch — audio disabled")
            self.converter = nil
            return false
        }
        converter.bitRate = Self.bitRate

        self.converter = converter
        self.sourceFormat = format
        self.outputFormat = output
        self.configData = converter.outputFormat.magicCookie
        self.pending = nil
        self.needsConfigFlag = true
        Log.info("audio: encoding \(Int(format.sampleRate))Hz \(format.channelCount)ch AAC-LC @ \(Self.bitRate / 1000)kbps")
        return true
    }

    /// AAC-LC's fixed frame size. The converter needs this many samples per
    /// channel before it can emit a real packet.
    private static let framesPerPacket: AVAudioFrameCount = 1024

    /// Samples carried over from previous chunks, waiting to complete a frame.
    private var pending: AVAudioPCMBuffer?

    /// Stage `pcm` and return exactly one AAC frame's worth of samples once
    /// enough have accumulated, or nil while still short.
    ///
    /// Any remainder past the frame boundary is kept for the next call, so no
    /// audio is dropped at chunk edges — a gap there would be an audible click.
    private func append(_ pcm: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let format = pcm.format
        let carried = pending?.frameLength ?? 0
        let total = carried + pcm.frameLength

        guard let combined = AVAudioPCMBuffer(pcmFormat: format,
                                              frameCapacity: total) else { return nil }
        combined.frameLength = total
        if let pending, carried > 0 { copy(pending, into: combined, at: 0, count: carried) }
        copy(pcm, into: combined, at: carried, count: pcm.frameLength)

        guard total >= Self.framesPerPacket else {
            pending = combined          // still short — carry it all forward
            return nil
        }

        guard let frame = AVAudioPCMBuffer(pcmFormat: format,
                                           frameCapacity: Self.framesPerPacket) else { return nil }
        frame.frameLength = Self.framesPerPacket
        copy(combined, into: frame, at: 0, count: Self.framesPerPacket, sourceOffset: 0)

        let leftover = total - Self.framesPerPacket
        if leftover > 0, let rest = AVAudioPCMBuffer(pcmFormat: format,
                                                     frameCapacity: leftover) {
            rest.frameLength = leftover
            copy(combined, into: rest, at: 0, count: leftover,
                 sourceOffset: Self.framesPerPacket)
            pending = rest
        } else {
            pending = nil
        }
        return frame
    }

    /// Copy `count` frames between buffers of the same format.
    ///
    /// Handles both interleaved and deinterleaved layouts: ScreenCaptureKit
    /// hands over deinterleaved float, where each channel lives in its own
    /// buffer, so copying only channel 0 would silently drop the right channel.
    private func copy(_ source: AVAudioPCMBuffer, into destination: AVAudioPCMBuffer,
                      at destinationOffset: AVAudioFrameCount, count: AVAudioFrameCount,
                      sourceOffset: AVAudioFrameCount = 0) {
        guard let src = source.floatChannelData, let dst = destination.floatChannelData else { return }
        // Interleaved: one buffer holds every channel (stride = channels) and
        // only floatChannelData[0] is valid. Deinterleaved: one per channel.
        let buffers = source.format.isInterleaved ? 1 : Int(source.format.channelCount)
        let stride = source.stride            // 1 when deinterleaved
        for channel in 0..<buffers {
            let from = src[channel].advanced(by: Int(sourceOffset) * stride)
            let to = dst[channel].advanced(by: Int(destinationOffset) * stride)
            to.update(from: from, count: Int(count) * stride)
        }
    }

    /// `encode` emits at most one 1024-sample frame per call and carries the
    /// rest, so callers must feed chunks of ≤ 1024 frames or the carry (=
    /// delay) grows without bound. Float PCM only (see `prepare`).
    static func slices(of pcm: AVAudioPCMBuffer) -> [AVAudioPCMBuffer] {
        guard pcm.frameLength > framesPerPacket, let src = pcm.floatChannelData else { return [pcm] }
        let buffers = pcm.format.isInterleaved ? 1 : Int(pcm.format.channelCount)
        let stride = pcm.stride
        var parts: [AVAudioPCMBuffer] = []
        var offset: AVAudioFrameCount = 0
        while offset < pcm.frameLength {
            let count = min(framesPerPacket, pcm.frameLength - offset)
            guard let part = AVAudioPCMBuffer(pcmFormat: pcm.format, frameCapacity: count),
                  let dst = part.floatChannelData else { break }
            part.frameLength = count
            for b in 0..<buffers {
                dst[b].update(from: src[b].advanced(by: Int(offset) * stride), count: Int(count) * stride)
            }
            parts.append(part)
            offset += count
        }
        return parts
    }

    /// One encoded packet, or nil when this buffer produced no output.
    struct Encoded {
        let data: Data
        let hasConfig: Bool
    }

    /// Encode one PCM buffer.
    ///
    /// AAC is framed in 1024-sample blocks, so a PCM buffer that does not fill
    /// one yields nothing and the converter keeps the remainder — returning nil
    /// here is ordinary, not an error.
    func encode(_ pcm: AVAudioPCMBuffer) -> Encoded? {
        guard let converter, let outputFormat else { return nil }

        let out = AVAudioCompressedBuffer(
            format: outputFormat,
            packetCapacity: 1,
            maximumPacketSize: converter.maximumOutputPacketSize)

        // Accumulate until a full AAC frame's worth of samples is available.
        //
        // ScreenCaptureKit delivers audio in whatever chunk size it likes, and
        // AAC-LC is framed in fixed 1024-sample blocks. Handing the converter a
        // short chunk makes it emit a stub packet a few bytes long instead of
        // nothing, and those went out as undecodable 6-byte payloads. Feeding
        // it only whole frames is what makes the output real AAC.
        guard let staged = append(pcm) else { return nil }

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: out, error: &conversionError) { _, outStatus in
            // Hand the converter this buffer exactly once. Returning it again
            // would re-encode the same audio; reporting .noDataNow instead lets
            // the converter emit what it has and ask again next call.
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return staged
        }

        switch status {
        case .haveData:
            break
        case .inputRanDry, .endOfStream:
            return nil          // not enough samples for a full AAC frame yet
        case .error:
            if let conversionError { Log.info("audio encode error: \(conversionError)") }
            return nil
        @unknown default:
            return nil
        }

        // A real AAC-LC frame at 128 kbps is a few hundred bytes. Anything tiny
        // is the converter emitting a stub because it did not have a full 1024
        // samples to work with — sending those produced a stream of 6-byte
        // payloads that failed to decode on every single packet. Drop them
        // rather than putting undecodable audio on the wire.
        // Fork: staging now always hands the converter whole 1024-sample
        // frames, so those stubs can't happen — and a floor of 16 bytes also
        // dropped real frames of digital silence (a few bytes each), leaving
        // the receiver to underrun and grow its buffer at every pause.
        guard out.byteLength > 0 else { return nil }
        let data = Data(bytes: out.data, count: Int(out.byteLength))

        // Flag the config on the first packet after a (re)configuration so a
        // receiver knows the cookie it holds applies to what follows.
        let hasConfig = needsConfigFlag
        needsConfigFlag = false
        return Encoded(data: data, hasConfig: hasConfig)
    }

    func reset() {
        converter?.reset()
        pending = nil   // stale samples would click on reconnect
        needsConfigFlag = true
    }
}
