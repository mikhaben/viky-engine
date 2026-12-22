import AVFoundation
import AudioToolbox
import Foundation
import Synchronization
import VikyEngineCore
import VikyRustCore

final class ProgressiveAACEncoder: ProgressiveUploadEncoder, @unchecked Sendable {
    private static let outputSampleRate: Double = SampleClock.sampleRate
    private static let bitRate: UInt32 = 32_000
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
    private let injectFailure: Bool
    private let control: Mutex<Control>
    private let worker: Task<Data?, Never>
    private let fallbackCount = Atomic<Int>(0)

    init(
        sampleRate: Double, maxSinglePartSamples: Int,
        injectFailure: Bool = false
    ) {
        self.sampleRate = sampleRate
        let minByTime = Int((Self.compressionFloorSeconds * sampleRate).rounded(.up))
        let minByBytes = (Self.compressionFloorBytes - Self.wavHeaderBytes + 1) / 2
        self.minSamples = max(minByTime, minByBytes)
        self.maxSinglePartSamples = maxSinglePartSamples
        self.injectFailure = injectFailure

        let (stream, continuation) = AsyncStream<Command>.makeStream()
        self.control = Mutex(Control(continuation: continuation))
        let minSamples = self.minSamples
        let maxSamples = self.maxSinglePartSamples
        self.worker = Task(priority: .utility) {
            await Self.runWorker(
                stream: stream, sampleRate: sampleRate, minSamples: minSamples,
                maxSinglePartSamples: maxSamples, injectFailure: injectFailure)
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
        maxSinglePartSamples: Int, injectFailure: Bool
    ) async -> Data? {
        var writer: InMemoryAACWriter?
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
                        writer = try InMemoryAACWriter(sampleRate: sampleRate)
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
        case audioFileFailed(OSStatus)
        case injected
    }

    private final class MemorySink {
        var data = Data()

        init() {
            data.reserveCapacity(65_536)
        }
    }

    private struct InMemoryAACWriter {
        private let sink: MemorySink
        private var audioFile: AudioFileID?
        private var extFile: ExtAudioFileRef?
        private let converter: AVAudioConverter?
        private let inputBuffer: AVAudioPCMBuffer?
        private let outputBuffer: AVAudioPCMBuffer?

        init(sampleRate: Double) throws {
            let sink = MemorySink()
            var outputASBD = AudioStreamBasicDescription(
                mSampleRate: ProgressiveAACEncoder.outputSampleRate,
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: 1_024,
                mBytesPerFrame: 0,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 0,
                mReserved: 0)
            var audioFileID: AudioFileID?
            let openStatus = AudioFileInitializeWithCallbacks(
                Unmanaged.passUnretained(sink).toOpaque(),
                { clientData, inPosition, requestCount, buffer, actualCount in
                    let storage = Unmanaged<MemorySink>.fromOpaque(clientData).takeUnretainedValue()
                    let start = Int(inPosition)
                    guard start >= 0, start <= storage.data.count else {
                        actualCount.pointee = 0
                        return kAudioFilePositionError
                    }
                    let available = min(Int(requestCount), storage.data.count - start)
                    if available > 0 {
                        storage.data.copyBytes(
                            to: buffer.assumingMemoryBound(to: UInt8.self), from: start..<(start + available))
                    }
                    actualCount.pointee = UInt32(available)
                    return noErr
                },
                { clientData, inPosition, requestCount, buffer, actualCount in
                    let storage = Unmanaged<MemorySink>.fromOpaque(clientData).takeUnretainedValue()
                    let start = Int(inPosition)
                    let length = Int(requestCount)
                    guard start >= 0, length >= 0 else {
                        actualCount.pointee = 0
                        return kAudioFilePositionError
                    }
                    if start == storage.data.count {
                        storage.data.append(buffer.assumingMemoryBound(to: UInt8.self), count: length)
                    } else {
                        let end = start + length
                        if end > storage.data.count {
                            storage.data.append(Data(count: end - storage.data.count))
                        }
                        storage.data.replaceSubrange(
                            start..<end, with: UnsafeRawBufferPointer(start: buffer, count: length))
                    }
                    actualCount.pointee = requestCount
                    return noErr
                },
                { clientData in
                    Int64(Unmanaged<MemorySink>.fromOpaque(clientData).takeUnretainedValue().data.count)
                },
                { clientData, inSize in
                    let storage = Unmanaged<MemorySink>.fromOpaque(clientData).takeUnretainedValue()
                    let targetSize = Int(inSize)
                    guard targetSize >= 0 else { return kAudioFilePositionError }
                    if targetSize < storage.data.count {
                        storage.data.removeSubrange(targetSize..<storage.data.count)
                    } else if targetSize > storage.data.count {
                        storage.data.append(Data(count: targetSize - storage.data.count))
                    }
                    return noErr
                },
                kAudioFileM4AType,
                &outputASBD,
                [],
                &audioFileID)
            guard openStatus == noErr, let audioFileID else {
                throw IncrementalError.audioFileFailed(openStatus)
            }

            var extFileRef: ExtAudioFileRef?
            let wrapStatus = ExtAudioFileWrapAudioFileID(audioFileID, true, &extFileRef)
            guard wrapStatus == noErr, let extFileRef else {
                AudioFileClose(audioFileID)
                throw IncrementalError.audioFileFailed(wrapStatus)
            }

            var clientASBD = AudioStreamBasicDescription(
                mSampleRate: ProgressiveAACEncoder.outputSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 32,
                mReserved: 0)
            let clientStatus = ExtAudioFileSetProperty(
                extFileRef, kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &clientASBD)
            guard clientStatus == noErr else {
                ExtAudioFileDispose(extFileRef)
                AudioFileClose(audioFileID)
                throw IncrementalError.audioFileFailed(clientStatus)
            }

            var audioConverter: AudioConverterRef?
            var converterSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
            if ExtAudioFileGetProperty(
                extFileRef, kExtAudioFileProperty_AudioConverter, &converterSize, &audioConverter
            ) == noErr, let audioConverter {
                var bitRate = ProgressiveAACEncoder.bitRate
                let rateStatus = AudioConverterSetProperty(
                    audioConverter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitRate)
                guard rateStatus == noErr else {
                    ExtAudioFileDispose(extFileRef)
                    AudioFileClose(audioFileID)
                    throw IncrementalError.audioFileFailed(rateStatus)
                }
            }

            let converter: AVAudioConverter?
            let inputBuffer: AVAudioPCMBuffer?
            let outputBuffer: AVAudioPCMBuffer?
            if sampleRate == ProgressiveAACEncoder.outputSampleRate {
                converter = nil
                inputBuffer = nil
                outputBuffer = nil
            } else {
                guard
                    let inputFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                    let targetFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32, sampleRate: ProgressiveAACEncoder.outputSampleRate,
                        channels: 1, interleaved: false),
                    let createdConverter = AVAudioConverter(from: inputFormat, to: targetFormat),
                    let createdInput = AVAudioPCMBuffer(
                        pcmFormat: inputFormat, frameCapacity: ProgressiveAACEncoder.chunkFrames),
                    let createdOutput = AVAudioPCMBuffer(
                        pcmFormat: targetFormat, frameCapacity: ProgressiveAACEncoder.chunkFrames)
                else {
                    ExtAudioFileDispose(extFileRef)
                    AudioFileClose(audioFileID)
                    throw IncrementalError.invalidFormat
                }
                converter = createdConverter
                inputBuffer = createdInput
                outputBuffer = createdOutput
            }

            self.sink = sink
            self.audioFile = audioFileID
            self.extFile = extFileRef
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
            let blockSize = Int(ProgressiveAACEncoder.chunkFrames)
            var offset = 0
            while offset < remaining.count {
                try Task.checkCancellation()
                let count = min(blockSize, remaining.count - offset)
                try writeSlice(remaining, offset: offset, count: count)
                offset += count
            }
            if let converter, let outputBuffer {
                try flushConverter(converter, into: outputBuffer)
            }
            try closeHandles()
            return sink.data
        }

        mutating func discard() {
            if let extFile {
                ExtAudioFileDispose(extFile)
                self.extFile = nil
            }
            if let audioFile {
                AudioFileClose(audioFile)
                self.audioFile = nil
            }
            sink.data.removeAll(keepingCapacity: false)
        }

        private mutating func closeHandles() throws {
            if let extFile {
                self.extFile = nil
                let status = ExtAudioFileDispose(extFile)
                if status != noErr {
                    if let audioFile {
                        self.audioFile = nil
                        AudioFileClose(audioFile)
                    }
                    throw IncrementalError.audioFileFailed(status)
                }
            }
            if let audioFile {
                self.audioFile = nil
                let status = AudioFileClose(audioFile)
                if status != noErr { throw IncrementalError.audioFileFailed(status) }
            }
        }

        private func writeSlice(_ samples: [Float], offset: Int, count: Int) throws {
            guard let converter, let inputBuffer, let outputBuffer else {
                try writePCM(samples, offset: offset, count: count)
                return
            }
            inputBuffer.frameLength = AVAudioFrameCount(count)
            guard let channel = inputBuffer.floatChannelData?[0] else { throw IncrementalError.invalidFormat }
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                channel.update(from: base + offset, count: count)
            }
            let feed = OneShotFeed(buffer: inputBuffer)
            let inputBlock: AVAudioConverterInputBlock = { _, status in feed.next(status) }
            while true {
                outputBuffer.frameLength = 0
                var error: NSError?
                switch converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock) {
                case .haveData: try writePCMBuffer(outputBuffer)
                case .inputRanDry: return
                case .endOfStream: return
                case .error: throw error ?? IncrementalError.conversionFailed
                @unknown default: throw IncrementalError.conversionFailed
                }
            }
        }

        private func flushConverter(_ converter: AVAudioConverter, into outputBuffer: AVAudioPCMBuffer) throws {
            let endBlock: AVAudioConverterInputBlock = { _, status in
                status.pointee = .endOfStream
                return nil
            }
            while true {
                outputBuffer.frameLength = 0
                var error: NSError?
                switch converter.convert(to: outputBuffer, error: &error, withInputFrom: endBlock) {
                case .haveData: try writePCMBuffer(outputBuffer)
                case .inputRanDry: continue
                case .endOfStream: return
                case .error: throw error ?? IncrementalError.conversionFailed
                @unknown default: throw IncrementalError.conversionFailed
                }
            }
        }

        private func writePCM(_ samples: [Float], offset: Int, count: Int) throws {
            guard let extFile else { throw IncrementalError.conversionFailed }
            let status = samples.withUnsafeBufferPointer { source -> OSStatus in
                guard let base = source.baseAddress else { return noErr }
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(count * MemoryLayout<Float>.stride),
                        mData: UnsafeMutableRawPointer(mutating: base + offset)))
                return ExtAudioFileWrite(extFile, UInt32(count), &bufferList)
            }
            guard status == noErr else { throw IncrementalError.audioFileFailed(status) }
        }

        private func writePCMBuffer(_ buffer: AVAudioPCMBuffer) throws {
            guard let extFile, let channel = buffer.floatChannelData?[0] else {
                throw IncrementalError.conversionFailed
            }
            let frames = buffer.frameLength
            guard frames > 0 else { return }
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: frames * UInt32(MemoryLayout<Float>.stride),
                    mData: UnsafeMutableRawPointer(channel)))
            let status = ExtAudioFileWrite(extFile, frames, &bufferList)
            guard status == noErr else { throw IncrementalError.audioFileFailed(status) }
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
