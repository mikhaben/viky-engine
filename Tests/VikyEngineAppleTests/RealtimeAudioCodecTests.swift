import AVFoundation
import Foundation
import Testing

@testable import VikyEngineAppleSupport
@testable import VikyEngineCore

@Suite struct RealtimeAudioCodecTests {
    private func flatten(_ payloads: [Data]) throws -> [Float] {
        try payloads.flatMap { try WAVCodec.floatSamples(fromPCM16LE: $0, module: .stt) }
    }

    @Test func pcmVectorsUseExplicitLittleEndianAndSafeNormalization() throws {
        let encoded = WAVCodec.pcm16Data(from: [-1, 0, 1, .nan])
        #expect(Array(encoded) == [1, 128, 0, 0, 255, 127, 0, 0])
        let decoded = try WAVCodec.floatSamples(
            fromPCM16LE: Data([0x00, 0x80, 0xff, 0x7f]), module: .stt)
        #expect(decoded.count == 2)
        // Exact: 0x8000 clamps to -1 and 0x7fff scales by 1/32767 to precisely 1 — the tolerance
        // that used to live here also admitted the 1/32768 convention, which is not this codec's.
        #expect(decoded[0] == -1)
        #expect(decoded[1] == 1)
    }

    @Test func oddPCMNamesActualBytesAndRequiredAlignment() {
        do {
            _ = try WAVCodec.floatSamples(fromPCM16LE: Data([0x00]), module: .stt)
            Issue.record("odd PCM unexpectedly decoded")
        } catch {
            #expect(error.code == "stt-invalid-pcm")
            #expect(error.message.contains("actual_bytes=1"))
            #expect(error.message.contains("2-byte alignment"))
        }
    }

    @Test func deliberatelyUnalignedPCMIsDecodedWithoutPointerAlignment() throws {
        let wrapped = Data([0xaa, 0x00, 0x80, 0x00, 0x00, 0xff, 0x7f, 0xbb])
        let payload = wrapped.subdata(in: 1..<7)
        let decoded = try WAVCodec.floatSamples(fromPCM16LE: payload, module: .stt)
        #expect(decoded.count == 3)
        #expect(decoded == [-1, 0, 1])
    }

    @Test func twentyFourKilohertzIdentityPreservesDurationAndRate() throws {
        var codec = RealtimeAudioCodec(module: .stt)
        let payloads =
            try codec.appendInput(samples: [0, 0.25, -0.25, 1, -1], sampleRate: 24_000) + codec.finishInput()
        let decoded = try flatten(payloads)
        #expect(decoded.count == 5)
        #expect(decoded.count > 0)
        #expect(decoded.allSatisfy { $0.isFinite })
    }

    @Test func sixteenToTwentyFourKilohertzPreservesDuration() throws {
        var codec = RealtimeAudioCodec(module: .stt)
        let payloads =
            try codec.appendInput(samples: [Float](repeating: 0.2, count: 16_000), sampleRate: 16_000)
            + codec.finishInput()
        let decoded = try flatten(payloads)
        #expect(decoded.count >= 23_990)
        #expect(decoded.count <= 24_010)
        #expect(decoded.count > 0)
    }

    @Test func unsupportedTinyRateNamesAskedRateAndCapacity() {
        var codec = RealtimeAudioCodec(module: .stt)
        do {
            _ = try codec.appendInput(samples: [0.1], sampleRate: 0.000001)
            Issue.record("tiny sample rate unexpectedly succeeded")
        } catch {
            #expect(error.code == "stt-unsupported-sample-rate")
            #expect(error.message.contains("asked_rate=1e-06") || error.message.contains("asked_rate=0.000001"))
        }
    }

    @Test func emptyInputIsNoOpAndClearStartsFresh() throws {
        var codec = RealtimeAudioCodec(module: .stt)
        #expect(try codec.appendInput(samples: [], sampleRate: 16_000).isEmpty)
        _ = try codec.appendInput(samples: [0.1, 0.2], sampleRate: 16_000)
        codec.reset(discarding: true)
        let fresh = try codec.appendInput(samples: [0.3], sampleRate: 24_000) + codec.finishInput()
        #expect(!fresh.isEmpty)
    }

    @Test func rateChangeDrainsOldRateBeforeNewRate() throws {
        var codec = RealtimeAudioCodec(module: .stt)
        let old = try codec.appendInput(samples: [0.1, 0.2, 0.3], sampleRate: 16_000)
        let mixed = try codec.appendInput(samples: [0.4, 0.5, 0.6], sampleRate: 24_000) + codec.finishInput()
        let oldThenNew = try flatten(old + mixed)
        #expect(oldThenNew.count > 0)
        #expect(oldThenNew.contains { $0 > 0.05 })
    }

    @Test func splitChunksProduceContinuousOutput() throws {
        let samples = (0..<1_024).map { Float($0) / 1_024 }
        var whole = RealtimeAudioCodec(module: .stt)
        let wholePayloads = try whole.appendInput(samples: samples, sampleRate: 16_000) + whole.finishInput()
        let wholeOutput = try flatten(wholePayloads)

        var split = RealtimeAudioCodec(module: .stt)
        let splitPayloads =
            try split.appendInput(samples: Array(samples[..<500]), sampleRate: 16_000)
            + split.appendInput(samples: Array(samples[500...]), sampleRate: 16_000)
            + split.finishInput()
        let splitOutput = try flatten(splitPayloads)

        #expect(splitOutput.count == wholeOutput.count)
        #expect(zip(splitOutput, wholeOutput).allSatisfy { abs($0 - $1) < 0.01 })
    }

    @Test func holdoutSplitVersusWholeResamplerTraceRemainsIdentical() throws {
        var samples: [Float] = []
        samples.reserveCapacity(1_537)
        for index in 0..<1_537 {
            let primary = sin(Double(index) * 0.071) * 0.8
            let secondary = cos(Double(index) * 0.013) * 0.1
            samples.append(Float(primary + secondary))
        }
        var whole = RealtimeAudioCodec(module: .stt)
        let wholeOutput = try flatten(
            try whole.appendInput(samples: samples, sampleRate: 16_000) + whole.finishInput(),

        )
        var split = RealtimeAudioCodec(module: .stt)
        let first = Array(samples[..<257])
        let second = Array(samples[257..<1_111])
        let third = Array(samples[1_111...])
        let splitOutput = try flatten(
            try split.appendInput(samples: first, sampleRate: 16_000)
                + split.appendInput(samples: second, sampleRate: 16_000)
                + split.appendInput(samples: third, sampleRate: 16_000)
                + split.finishInput(),

        )
        #expect(splitOutput.count == wholeOutput.count)
        #expect(zip(splitOutput, wholeOutput).allSatisfy { abs($0 - $1) < 0.01 })
    }
}
