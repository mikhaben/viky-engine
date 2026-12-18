import AVFoundation
import AudioToolbox
import Foundation
import Synchronization
import VikyEngineCore
import os

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "audio-input")

/// Converts one serial CoreAudio tap into the engine's mono Float32 chunks.
///
/// `@unchecked Sendable` invariant: `converter`, `converterFormat`, and `outFormat` are touched
/// only from inside ``consume(_:)``, which the tap calls on a single serial thread; `sink` is a
/// `Sendable` continuation; `cursor` is a `Mutex` because teardown reads it from the controlling
/// thread.
final class CaptureTap: @unchecked Sendable {
    private var converter: AVAudioConverter?
    private var converterFormat: AVAudioFormat?
    private var secondsHeldByConverter = 0.0
    private let outFormat: AVAudioFormat
    private let sink: AsyncStream<AudioChunk>.Continuation
    private let timestampSink: (@Sendable (AudioChunk, UInt64) -> Void)?
    private let cursor: Mutex<Int64>
    private let delivered = Mutex(0)
    private let signalled = Mutex(false)
    private let countsLostAudio: Bool

    static func requestedBufferSize(
        sampleRate: Double, timestamped: Bool, meetingCapture: Bool, voiceProcessing: Bool
    ) -> AVAudioFrameCount {
        let maximumFrames: AVAudioFrameCount = 4_096
        guard timestamped, !meetingCapture, !voiceProcessing, sampleRate.isFinite, sampleRate > 0 else {
            return maximumFrames
        }
        let framesInOneHundredMilliseconds = sampleRate / 10
        return AVAudioFrameCount(min(Double(maximumFrames), max(1, framesInOneHundredMilliseconds)))
    }

    init(
        outFormat: AVAudioFormat,
        sink: AsyncStream<AudioChunk>.Continuation,
        startSample: Int64,
        timestampSink: (@Sendable (AudioChunk, UInt64) -> Void)? = nil,
        countsLostAudio: Bool = false
    ) {
        self.outFormat = outFormat
        self.countsLostAudio = countsLostAudio
        self.sink = sink
        self.timestampSink = timestampSink
        self.cursor = Mutex(startSample)
    }

    /// Where the next chunk would start. Read after teardown to seed the next graph.
    var position: Int64 { cursor.withLock { $0 } }

    /// How many chunks this tap has handed downstream. A graph that started cleanly but has never
    /// called its tap looks identical to a live one in every format and status property the input
    /// node exposes, so chunks arriving is the capture watchdog's first liveness test.
    var deliveredChunks: Int { delivered.withLock { $0 } }

    /// Whether any sample this tap forwarded was non-zero. A muted device, a closed-lid built-in
    /// microphone, and a Bluetooth link carrying no microphone all convert to exact zeros, which is
    /// how the watchdog tells them from a quiet room: a live microphone's own noise floor is never
    /// exactly zero. The graph's first chunk is silent even on a live input, which is why the
    /// watchdog waits for several chunks before it believes a `false` here.
    var hasSignal: Bool { signalled.withLock { $0 } }

    /// Copies channel 0 of `buffer` into a mono Float32 buffer at the same rate. Returns the
    /// buffer itself when it is already mono.
    ///
    /// Multi-channel input is folded here, *before* the converter sees it, so the converter only
    /// ever changes the sample rate. `AVAudioConverter` cannot be trusted with that fold: a
    /// voice-processed input node emits a `DiscreteInOrder` layout (nine identical channels on
    /// macOS 26.6, five on earlier builds; three on the plain built-in array), and converting such a
    /// layout to mono produces frames of exact zeros — every take then fails the silence gate.
    /// Hardware receipt 2026-09-19 and `CaptureTapTests`.
    ///
    /// Channel 0, not an average: the voice-processed node emits identical channels, so either
    /// works there, but the plain built-in array (`DiscreteInOrder|3`) is three spatially separated
    /// microphones, and summing their delayed copies comb-filters the voice. Pinned by
    /// `CaptureTapTests.invertedSecondChannelDoesNotCancelChannelZero`.
    static func foldedToMono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channels = Int(buffer.format.channelCount)
        guard channels > 1 else { return buffer }
        let frames = Int(buffer.frameLength)
        guard let source = buffer.floatChannelData,
            let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: buffer.format.sampleRate,
                channels: 1,
                interleaved: false),
            let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(max(frames, 1))),
            let target = mono.floatChannelData
        else { return nil }
        mono.frameLength = AVAudioFrameCount(frames)
        let out = target[0]
        if buffer.format.isInterleaved {
            let interleaved = source[0]
            for frame in 0..<frames { out[frame] = interleaved[frame * channels] }
        } else {
            out.update(from: source[0], count: frames)
        }
        return mono
    }

    /// Removes this tap from its graph before the graph is rebuilt or torn down.
    func remove(from engine: AVAudioEngine) {
        engine.inputNode.removeTap(onBus: 0)
    }

    func consume(_ buffer: AVAudioPCMBuffer, hostTime: UInt64 = 0) {
        guard let mono = Self.foldedToMono(buffer) else {
            log.error(
                "tap.fold outcome=dropped channels=\(buffer.format.channelCount, privacy: .public) frames=\(buffer.frameLength, privacy: .public)"
            )
            countLost(seconds: Double(buffer.frameLength) / buffer.format.sampleRate)
            return
        }
        guard let (converted, leadSeconds) = convert(mono), let data = converted.floatChannelData else {
            log.error("tap.convert outcome=dropped frames=\(mono.frameLength, privacy: .public)")
            return
        }
        let samples = Array(
            UnsafeBufferPointer(start: data[0], count: Int(converted.frameLength)))
        let startSample = cursor.withLock { cursor -> Int64 in
            defer { cursor += Int64(samples.count) }
            return cursor
        }
        let chunk = AudioChunk(samples: samples, startSample: startSample)
        delivered.withLock { $0 += 1 }
        if !hasSignal, samples.contains(where: { $0 != 0 }) { signalled.withLock { $0 = true } }
        guard let timestampSink else {
            _ = sink.yield(chunk)
            return
        }
        let lead = AudioConvertNanosToHostTime(UInt64(max(0, leadSeconds) * 1_000_000_000))
        timestampSink(chunk, hostTime > lead ? hostTime - lead : hostTime)
    }

    private func countLost(seconds: Double) {
        guard countsLostAudio, seconds.isFinite else { return }
        let samples = Int64((max(0, seconds) * outFormat.sampleRate).rounded())
        cursor.withLock { $0 += samples }
    }

    /// Builds the converter from the buffer in hand rather than from a format read before the tap
    /// was installed. A Bluetooth headset in its output-only profile reports a stale rate, and a tap
    /// installed against a format the hardware disagrees with delivers nothing at all, silently
    /// (`listnr/Sources/ListnrCore/Capture/MicCapture.swift:154-158`). Touched only from `consume`,
    /// which the tap calls on one serial thread, so both cached fields remain thread-confined.
    private func converter(for format: AVAudioFormat) -> AVAudioConverter? {
        if let converter, converterFormat == format { return converter }
        guard let rebuilt = AVAudioConverter(from: format, to: outFormat) else { return nil }
        countLost(seconds: secondsHeldByConverter)
        converter = rebuilt
        converterFormat = format
        secondsHeldByConverter = 0
        return rebuilt
    }

    /// One `convert` pull per tap buffer; `.noDataNow` after the single hand-off keeps the converter
    /// from blocking for more input than the tap has. Ported from the hardware-verified phase-0
    /// spike (`Spikes/Sources/spike/Support.swift`, branch `spike/interaction-engine-phase0`).
    private func convert(_ buffer: AVAudioPCMBuffer) -> (converted: AVAudioPCMBuffer, leadSeconds: Double)? {
        let bufferSeconds = Double(buffer.frameLength) / buffer.format.sampleRate
        guard let converter = converter(for: buffer.format) else {
            countLost(seconds: bufferSeconds)
            return nil
        }
        let leadSeconds = secondsHeldByConverter
        let pendingSeconds = max(0, leadSeconds) + bufferSeconds
        let capacity = AVAudioFrameCount((pendingSeconds * outFormat.sampleRate).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else {
            countLost(seconds: bufferSeconds)
            return nil
        }
        let scratch = ConversionScratch(buffer: buffer)
        var conversionError: NSError?
        let status = converter.convert(to: out, error: &conversionError) { @Sendable _, outStatus in
            if scratch.handedOver {
                outStatus.pointee = .noDataNow
                return nil
            }
            scratch.handedOver = true
            outStatus.pointee = .haveData
            return scratch.buffer
        }
        guard status != .error, conversionError == nil else {
            countLost(seconds: bufferSeconds)
            return nil
        }
        secondsHeldByConverter += bufferSeconds - Double(out.frameLength) / outFormat.sampleRate
        return out.frameLength > 0 ? (out, leadSeconds) : nil
    }
}

/// The one buffer handed to `AVAudioConverter` and the flag that says it has been handed over.
///
/// A box rather than two locals because `AVAudioConverterInputBlock` is imported `@Sendable`, which
/// forbids capturing a non-`Sendable` buffer or mutating a captured `var`. `@unchecked` is honest
/// here: the converter's contract is that it calls the input block synchronously, only from the
/// thread that called `convert(to:error:withInputFrom:)`, and never after that call returns.
final class ConversionScratch: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var handedOver = false

    init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }
}

// MARK: - Permission

/// Starting an `AVAudioEngine` with an input tap before TCC has granted the microphone fails with
/// `kAUStartIO` (-10867) instead of prompting — verified in the phase-0 spike — so capture asks
/// first and blocks on the system prompt when the answer is not yet known.
package enum MicPermission {
    package static func ensure(
        status: (@Sendable () -> AVAuthorizationStatus)? = nil,
        requester: (@Sendable (AVMediaType, @escaping @Sendable (Bool) -> Void) -> Void)? = nil
    ) async throws {
        let status = status ?? { AVCaptureDevice.authorizationStatus(for: .audio) }
        let requester =
            requester ?? { mediaType, completion in
                AVCaptureDevice.requestAccess(for: mediaType, completionHandler: completion)
            }
        switch status() {
        case .authorized:
            return
        case .notDetermined:
            requester(.audio, { _ in })
            let deadline = ContinuousClock.now + permissionDeadline
            while Task.isCancelled == false {
                guard status() == .notDetermined else { break }
                guard ContinuousClock.now < deadline else { throw permissionTimeout }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
            guard status() == .authorized else { throw denied }
        default:
            throw denied
        }
    }

    /// D16 receipt: the user is bounded by the time it takes to answer one TCC dialog.
    private static let permissionDeadline: Duration = .seconds(60)

    private static let permissionTimeout = EngineFailure(
        module: .audioInput,
        kind: .recoverable,
        code: "mic-permission-timeout",
        message: "Microphone permission did not resolve within 60 seconds."
    )

    private static let denied = EngineFailure(
        module: .audioInput,
        kind: .recoverable,
        code: "mic-denied",
        message: "Microphone access was denied.")
}
