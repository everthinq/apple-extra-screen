// AudioSupport.swift — the small pieces the audio files shared with the
// main OpenDisplay app (FrameCodec, AudioPacket, AudioJitterBuffer,
// AudioPlayer, copied verbatim from github.com/everthinq/apple-extra-screen)
// expect from that app: its log and the frame-type enum.

import Foundation

enum Log {
    static func info(_ message: String) { NSLog("%@", message) }
}

/// Body kinds in the tagged framing of protocol 4 (PROTOCOL.md §4.1).
enum FrameType: UInt8 {
    case video = 0      // Annex B H.264
    case json = 1       // control message
    case audio = 2      // compressed audio packet (AudioPacket)
}
