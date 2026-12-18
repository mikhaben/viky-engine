import AVFoundation

/// Builds the one PCM format shared by capture, playback, upload, and realtime codecs.
package func monoFloat32(at rate: Double) -> AVAudioFormat? {
    AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: rate,
        channels: 1,
        interleaved: false)
}
