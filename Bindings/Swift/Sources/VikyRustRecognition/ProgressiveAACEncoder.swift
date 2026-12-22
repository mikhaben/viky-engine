import AVFoundation
import Foundation
import Synchronization
import VikyEngineCore
import VikyRustCore

final class ProgressiveAACEncoder: ProgressiveUploadEncoder, @unchecked Sendable {
    private static let outputSampleRate: Double = SampleClock.sampleRate
    private static let bitRate = 32_000
    private static let chunkFrames: AVAudioFrameCount = 4_096
    private static let compressionFloorSeconds: Double = 5.0
    private static let compressionFloorBytes = 200 * 1024
    private static let wavHeaderBytes = 44

    private enum Command: Sendable {
        case samples([Float])
        case finish
    }

    private struct Control {
        var totalSamples = 0
        var isClosed = false
        var continuation: AsyncStream<Command>.Continuation?
    }

    private let sampleRate: Double
    private let minSamples: Int
    private let maxSinglePartSamples: Int
    private let directory: URL
    private let injectFailure: Bool
    private let control: Mutex<Control>
    private let worker: Task<Data?, Never>
    private let fallbackCount = Atomic<Int>(0)

    init(
        sampleRate: Double, maxSinglePartSamples: Int,
        directory: URL = FileManager.default.temporaryDirectory,
        injectFailure: Bool = false
    ) {
        self.sampleRate = sampleRate
        let minByTime = Int((Self.compressionFloorSeconds * sampleRate).rounded(.up))
        let minByBytes = (Self.compressionFloorBytes - Self.wavHeaderBytes + 1) / 2
        self.minSamples = max(minByTime, minByBytes)
        self.maxSinglePartSamples = maxSinglePartSamples
        self.directory = directory
        self.injectFailure = injectFailure

        let (stream, continuation) = AsyncStream<Command>.makeStream()
        self.control = Mutex(Control(continuation: continuation))
        let minSamples = self.minSamples
        let maxSamples = self.maxSinglePartSamples
        self.worker = Task(priority: .utility) {
            await Self.runWorker(
                stream: stream, sampleRate: sampleRate, minSamples: minSamples,
                maxSinglePartSamples: maxSamples, directory: directory, injectFailure: injectFailure)
        }
    }

    deinit {
        cancel()
    }

    var encodedSampleCount: Int { control.withLock { $0.totalSamples } }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let action: (continuation: AsyncStream<Command>.Continuation?, shouldCancel: Bool) = control.withLock { state in
            guard !state.isClosed else { return (nil, false) }
            state.totalSamples += samples.count
            if state.totalSamples > maxSinglePartSamples {
                state.isClosed = true
                let continuation = state.continuation
                state.continuation = nil
                return (continuation, true)
            }
            return (state.continuation, false)
        }
        if action.shouldCancel {
            action.continuation?.finish()
            worker.cancel()
        } else {
            action.continuation?.yield(.samples(samples))
        }
    }

    func finish(expectedSamples: Int) async -> Data? {
        let (matches, continuation) = control.withLock { state -> (Bool, AsyncStream<Command>.Continuation?) in
            guard !state.isClosed else { return (false, nil) }
            state.isClosed = true
            let continuation = state.continuation
            state.continuation = nil
            return (state.totalSamples == expectedSamples && state.totalSamples >= minSamples, continuation)
        }
        guard matches else {
            continuation?.finish()
            worker.cancel()
            _ = await worker.value
            return nil
        }
        continuation?.yield(.finish)
        continuation?.finish()
        let data = await worker.value
        if data == nil { _ = fallbackCount.wrappingAdd(1, ordering: .relaxed) }
        return data
    }

    func cancel() {
        let continuation = control.withLock { state -> AsyncStream<Command>.Continuation? in
            state.isClosed = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.finish()
        worker.cancel()
    }

    private static func runWorker(
        stream: AsyncStream<Command>, sampleRate: Double, minSamples: Int,
        maxSinglePartSamples: Int, directory: URL, injectFailure: Bool
    ) async -> Data? {
        var writer: IncrementalWriter?
        var pending: [Float] = []
        var totalBuffered = 0
        var failed = false
        var finished = false
        defer { writer?.discard() }

        for await command in stream {
            if Task.isCancelled { return nil }
            switch command {
            case .samples(let chunk):
                guard !failed else { continue }
                totalBuffered += chunk.count
                if totalBuffered > maxSinglePartSamples {
                    failed = true
                    writer?.discard()
                    writer = nil
                    pending.removeAll(keepingCapacity: false)
                    continue
                }
                pending.append(contentsOf: chunk)
                guard totalBuffered >= minSamples else { continue }
                if writer == nil {
                    do {
                        if injectFailure { throw IncrementalError.injected }
                        writer = try IncrementalWriter(sampleRate: sampleRate, directory: directory)
                    } catch {
                        failed = true
                        pending.removeAll(keepingCapacity: false)
                        continue
                    }
                }
                do {
                    try writer?.drainFullBlocks(from: &pending)
                } catch {
                    failed = true
                    writer?.discard()
                    writer = nil
                    pending.removeAll(keepingCapacity: false)
                }
            case .finish:
                finished = true
            }
        }

        guard finished, !failed, !Task.isCancelled, var active = writer else { return nil }
        writer = nil
        do {
            return try active.finish(remaining: pending)
        } catch {
            active.discard()
            return nil
        }
    }

    private enum IncrementalError: Error {
        case invalidFormat
        case conversionFailed
        case injected
    }

    private struct IncrementalWriter {
        private let url: URL
        private var file: AVAudioFile?
        private let inputFormat: AVAudioFormat
        private let converter: AVAudioConverter?
        private let inputBuffer: AVAudioPCMBuffer
        private let outputBuffer: AVAudioPCMBuffer?

        init(sampleRate: Double, directory: URL) throws {
            let url = directory.appending(path: "\(UUID().uuidString)-progressive-upload.m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: ProgressiveAACEncoder.outputSampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: ProgressiveAACEncoder.bitRate,
            ]
            let file = try AVAudioFile(forWriting: url, settings: settings)
            guard
                let inputFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                let inputBuffer = AVAudioPCMBuffer(
                    pcmFormat: inputFormat, frameCapacity: ProgressiveAACEncoder.chunkFrames)
            else {
                try? FileManager.default.removeItem(at: url)
                throw IncrementalError.invalidFormat
            }
            let directWrite =
                file.processingFormat.sampleRate == inputFormat.sampleRate
                && file.processingFormat.channelCount == 1
                && file.processingFormat.commonFormat == .pcmFormatFloat32
                && !file.processingFormat.isInterleaved
            let converter: AVAudioConverter?
            let outputBuffer: AVAudioPCMBuffer?
            if directWrite {
                converter = nil
                outputBuffer = nil
            } else {
                guard let createdConverter = AVAudioConverter(from: inputFormat, to: file.processingFormat),
                    let createdOutput = AVAudioPCMBuffer(
                        pcmFormat: file.processingFormat, frameCapacity: ProgressiveAACEncoder.chunkFrames)
                else {
                    try? FileManager.default.removeItem(at: url)
                    throw IncrementalError.invalidFormat
                }
                converter = createdConverter
                outputBuffer = createdOutput
            }
            self.url = url
            self.file = file
            self.inputFormat = inputFormat
            self.converter = converter
            self.inputBuffer = inputBuffer
            self.outputBuffer = outputBuffer
        }

        mutating func drainFullBlocks(from pending: inout [Float]) throws {
            let blockSize = Int(ProgressiveAACEncoder.chunkFrames)
            var offset = 0
            while pending.count - offset >= blockSize {
                try Task.checkCancellation()
                try writeSlice(pending, offset: offset, count: blockSize)
                offset += blockSize
            }
            if offset > 0 { pending.removeFirst(offset) }
        }

        mutating func finish(remaining: [Float]) throws -> Data {
            defer {
                file = nil
                try? FileManager.default.removeItem(at: url)
            }
            let blockSize = Int(ProgressiveAACEncoder.chunkFrames)
            var offset = 0
            while offset < remaining.count {
                try Task.checkCancellation()
                let count = min(blockSize, remaining.count - offset)
                try writeSlice(remaining, offset: offset, count: count)
                offset += count
            }
            if let converter, let outputBuffer, let file {
                try flushConverter(converter, into: outputBuffer, file: file)
            }
            file = nil
            return try Data(contentsOf: url)
        }

        mutating func discard() {
            file = nil
            try? FileManager.default.removeItem(at: url)
        }

        private func writeSlice(_ samples: [Float], offset: Int, count: Int) throws {
            guard let file else { throw IncrementalError.conversionFailed }
            inputBuffer.frameLength = AVAudioFrameCount(count)
            guard let channel = inputBuffer.floatChannelData?[0] else { throw IncrementalError.invalidFormat }
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                channel.update(from: base + offset, count: count)
            }
            guard let converter, let outputBuffer else {
                try file.write(from: inputBuffer)
                return
            }
            let feed = OneShotFeed(buffer: inputBuffer)
            let inputBlock: AVAudioConverterInputBlock = { _, status in feed.next(status) }
            while true {
                outputBuffer.frameLength = 0
                var error: NSError?
                switch converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock) {
                case .haveData: try file.write(from: outputBuffer)
                case .inputRanDry: return
                case .endOfStream: return
                case .error: throw error ?? IncrementalError.conversionFailed
                @unknown default: throw IncrementalError.conversionFailed
                }
            }
        }

        private func flushConverter(
            _ converter: AVAudioConverter, into outputBuffer: AVAudioPCMBuffer, file: AVAudioFile
        ) throws {
            let endBlock: AVAudioConverterInputBlock = { _, status in
                status.pointee = .endOfStream
                return nil
            }
            while true {
                outputBuffer.frameLength = 0
                var error: NSError?
                switch converter.convert(to: outputBuffer, error: &error, withInputFrom: endBlock) {
                case .haveData: try file.write(from: outputBuffer)
                case .inputRanDry: continue
                case .endOfStream: return
                case .error: throw error ?? IncrementalError.conversionFailed
                @unknown default: throw IncrementalError.conversionFailed
                }
            }
        }
    }

    private final class OneShotFeed: @unchecked Sendable {
        private let buffer: AVAudioPCMBuffer
        private var consumed = false

        init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
    }
}
