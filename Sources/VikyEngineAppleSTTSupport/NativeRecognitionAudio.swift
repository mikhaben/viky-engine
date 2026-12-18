import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

public enum NativeRecognitionAudio {
    public static func aac(from samples: [Float], sampleRate: Double) throws -> Data {
        try AACEncoder.m4aData(from: samples, sampleRate: sampleRate)
    }
}

public struct NativeRealtimePCM: Sendable {
    public static let sampleRate = RealtimeAudioCodec.outputSampleRate

    private var codec = RealtimeAudioCodec(module: .stt)

    public init() {}

    public mutating func append(_ samples: [Float], sampleRate: Double) throws(EngineFailure) -> [Data] {
        try codec.appendInput(samples: samples, sampleRate: sampleRate)
    }

    public mutating func finish() throws(EngineFailure) -> [Data] {
        try codec.finishInput()
    }
}
