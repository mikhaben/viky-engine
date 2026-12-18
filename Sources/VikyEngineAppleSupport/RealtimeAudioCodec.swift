import AVFoundation
import Foundation
import VikyEngineCore

/// Stateful public-PCM ↔ provider-PCM conversion.
///
/// One converter stays alive for a source rate so AVAudioConverter can carry resampling state over
/// chunk boundaries. `AVAudioConverter` invokes its input block synchronously from `convert`; the
/// private source box is `@unchecked Sendable` only for that call and never escapes it.
package struct RealtimeAudioCodec: Sendable {
    package static let outputSampleRate: Double = 24_000

    private let module: ModuleKind
    private var converter: AVAudioConverter?
    private var inputRate: Double?
    private var inputFrameCount = 0
    private var emittedOutputFrameCount = 0

    package init(module: ModuleKind) {
        self.module = module
    }

    /// Converts one public Float32 chunk to zero or more headerless PCM16 wire payloads.
    /// A rate change first drains and resets the old converter, preserving ordering.
    package mutating func appendInput(samples: [Float], sampleRate: Double) throws(EngineFailure) -> [Data] {
        try validate(sampleRate: sampleRate)
        guard !samples.isEmpty else { return [] }

        var output: [Data] = []
        if inputRate != sampleRate {
            output += try finishInput()
            if sampleRate == Self.outputSampleRate {
                inputRate = sampleRate
            } else {
                try makeConverter(for: sampleRate)
            }
        }
        if sampleRate == Self.outputSampleRate {
            output.append(WAVCodec.pcm16Data(from: samples))
            return output
        }
        guard let converter else {
            throw failure(
                code: "\(module.rawValue)-converter-unavailable",
                message: "could not create converter for asked_rate=\(sampleRate)"
            )
        }

        let input = try InputBox(samples: samples, format: converter.inputFormat, module: module)
        let converted = try convert(input: input, converter: converter, endOfStream: false)
        inputFrameCount += samples.count
        emittedOutputFrameCount += converted.reduce(0) { $0 + $1.count / 2 }
        output += converted
        return output
    }

    /// Drains converter priming/trailing output and resets it for the next utterance.
    package mutating func finishInput() throws(EngineFailure) -> [Data] {
        guard let converter else { return [] }
        let input = EmptyInputBox()
        let drained = try convert(input: input, converter: converter, endOfStream: true)
        let expectedFrames = Int(
            (Double(inputFrameCount) * Self.outputSampleRate / converter.inputFormat.sampleRate).rounded())
        let remainingFrames = max(0, expectedFrames - emittedOutputFrameCount)
        let output = Self.prefixFrames(drained, count: remainingFrames)
        converter.reset()
        self.converter = nil
        inputRate = nil
        inputFrameCount = 0
        emittedOutputFrameCount = 0
        return output
    }

    /// Discards converter remainder and resets the next append as a fresh utterance.
    package mutating func reset(discarding: Bool) {
        if discarding { converter?.reset() }
        converter = nil
        inputRate = nil
        inputFrameCount = 0
        emittedOutputFrameCount = 0
    }

    private func validate(sampleRate: Double) throws(EngineFailure) {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw failure(
                code: "\(module.rawValue)-unsupported-sample-rate",
                message: "sample rate must be finite and greater than zero; asked_rate=\(sampleRate)"
            )
        }
    }

    private mutating func makeConverter(for rate: Double) throws(EngineFailure) {
        guard
            rate.isFinite,
            rate > 0,
            rate <= Double(UInt32.max)
        else {
            throw failure(
                code: "\(module.rawValue)-unsupported-sample-rate",
                message: "unsupported sample rate; asked_rate=\(rate), output_rate=\(Self.outputSampleRate)"
            )
        }
        guard
            let inputFormat = monoFloat32(at: rate),
            let outputFormat = monoFloat32(at: Self.outputSampleRate),
            let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        else {
            throw failure(
                code: "\(module.rawValue)-unsupported-sample-rate",
                message: "unsupported sample rate; asked_rate=\(rate), output_rate=\(Self.outputSampleRate)"
            )
        }
        // Live input cannot seek backward to provide a priming prefix. The documented `.none`
        // method also makes the converter's reported prime information representable for a
        // streaming buffer instead of relying on an uninitialized platform default.
        converter.primeMethod = .none
        self.converter = converter
        inputRate = rate
        inputFrameCount = 0
        emittedOutputFrameCount = 0
    }

    private static func prefixFrames(_ payloads: [Data], count: Int) -> [Data] {
        guard count >= 0 else { return [] }
        var remaining = count
        var result: [Data] = []
        for payload in payloads where remaining > 0 {
            let frames = min(remaining, payload.count / 2)
            result.append(payload.prefix(frames * 2))
            remaining -= frames
        }
        return result
    }

    private func convert(
        input: any ConversionInput,
        converter: AVAudioConverter,
        endOfStream: Bool
    ) throws(EngineFailure) -> [Data] {
        let inputFrames = input.frameCount
        let ratio = Self.outputSampleRate / converter.inputFormat.sampleRate
        let prime = converter.primeInfo
        let estimated =
            Double(inputFrames) * ratio
            + Double(max(0, prime.leadingFrames))
            + Double(max(0, prime.trailingFrames))
        guard estimated.isFinite, estimated >= 0, estimated <= Double(UInt32.max) else {
            throw failure(
                code: "\(module.rawValue)-unsupported-sample-rate",
                message:
                    "converter capacity is not representable; asked_rate=\(converter.inputFormat.sampleRate), capacity=\(estimated)"
            )
        }
        let capacity = max(1, AVAudioFrameCount(estimated.rounded(.up)))
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw failure(
                code: "\(module.rawValue)-unsupported-sample-rate",
                message:
                    "converter output capacity allocation failed; asked_rate=\(converter.inputFormat.sampleRate), capacity=\(capacity)"
            )
        }

        var outputs: [Data] = []
        let source = input
        var status: AVAudioConverterOutputStatus = .inputRanDry
        repeat {
            outBuffer.frameLength = 0
            var conversionError: NSError?
            status = converter.convert(to: outBuffer, error: &conversionError) { @Sendable _, inputStatus in
                source.next(inputStatus, endOfStream: endOfStream)
            }
            if let conversionError {
                throw failure(
                    code: "\(module.rawValue)-audio-conversion-failed",
                    message:
                        "audio conversion failed for asked_rate=\(converter.inputFormat.sampleRate): \(conversionError.localizedDescription)"
                )
            }
            if outBuffer.frameLength > 0, let channel = outBuffer.floatChannelData {
                let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(outBuffer.frameLength)))
                outputs.append(WAVCodec.pcm16Data(from: samples))
            }
            if status == .error {
                throw failure(
                    code: "\(module.rawValue)-audio-conversion-failed",
                    message: "audio conversion failed for asked_rate=\(converter.inputFormat.sampleRate)"
                )
            }
            if !endOfStream { break }
            if status == .endOfStream || (status == .inputRanDry && outBuffer.frameLength == 0) { break }
        } while true
        return outputs
    }

    private func failure(code: String, message: String) -> EngineFailure {
        EngineFailure(module: module, kind: .recoverable, code: code, message: message)
    }
}

private protocol ConversionInput: AnyObject, Sendable {
    var frameCount: Int { get }
    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>, endOfStream: Bool) -> AVAudioBuffer?
}

private final class InputBox: ConversionInput, @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer
    private(set) var handedOff = false
    let frameCount: Int

    init(samples: [Float], format: AVAudioFormat, module: ModuleKind) throws(EngineFailure) {
        guard samples.count <= Int(AVAudioFrameCount.max) else {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "\(module.rawValue)-unsupported-sample-rate",
                message:
                    "input frame count is not representable; asked_frames=\(samples.count), max_frames=\(AVAudioFrameCount.max)"
            )
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "\(module.rawValue)-audio-conversion-failed",
                message: "could not allocate input buffer; asked_frames=\(samples.count)"
            )
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData else {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "\(module.rawValue)-audio-conversion-failed",
                message: "converter input format did not provide a mono Float32 channel"
            )
        }
        samples.withUnsafeBufferPointer { source in
            channel[0].update(from: source.baseAddress!, count: samples.count)
        }
        self.buffer = buffer
        frameCount = samples.count
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>, endOfStream: Bool) -> AVAudioBuffer? {
        guard !handedOff else {
            status.pointee = endOfStream ? .endOfStream : .noDataNow
            return nil
        }
        handedOff = true
        status.pointee = .haveData
        return buffer
    }
}

private final class EmptyInputBox: ConversionInput, @unchecked Sendable {
    let frameCount = 0
    private var sent = false

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>, endOfStream: Bool) -> AVAudioBuffer? {
        guard !sent else {
            status.pointee = .endOfStream
            return nil
        }
        sent = true
        status.pointee = .endOfStream
        return nil
    }
}
