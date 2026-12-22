import AudioToolbox
import Foundation
import Synchronization
import VikyEngineCore

struct CloudStartBufferEmitter: Sendable {
    static let defaultStartBufferSeconds = 0.25
    static let defaultChunkSeconds = 0.15

    private let startBufferSeconds: Double
    private let chunkSeconds: Double
    private var sampleRate: Double = 0
    private var pending: [Float] = []
    private var emittedFirst = false
    private(set) var totalEmittedFrames = 0

    init(
        startBufferSeconds: Double = CloudStartBufferEmitter.defaultStartBufferSeconds,
        chunkSeconds: Double = CloudStartBufferEmitter.defaultChunkSeconds
    ) {
        self.startBufferSeconds = startBufferSeconds
        self.chunkSeconds = chunkSeconds
    }

    mutating func append(_ samples: [Float], sampleRate: Double) -> [TTSChunk] {
        guard samples.isEmpty == false else { return [] }
        self.sampleRate = sampleRate
        pending.append(contentsOf: samples)
        let threshold = max(1, Int((sampleRate * (emittedFirst ? chunkSeconds : startBufferSeconds)).rounded(.up)))
        guard pending.count >= threshold else { return [] }
        let chunk = TTSChunk(samples: pending, sampleRate: sampleRate)
        totalEmittedFrames += pending.count
        pending.removeAll(keepingCapacity: true)
        emittedFirst = true
        return [chunk]
    }

    mutating func finish() -> TTSChunk? {
        guard pending.isEmpty == false, sampleRate > 0 else { return nil }
        let chunk = TTSChunk(samples: pending, sampleRate: sampleRate)
        totalEmittedFrames += pending.count
        pending.removeAll(keepingCapacity: false)
        emittedFirst = true
        return chunk
    }
}

enum CloudMP3StreamDecoder {
    private static let maxDecodedAudioSeconds: Int64 = 40 * 60

    static func decode(
        _ chunks: AsyncThrowingStream<Data, any Error>,
        source: String,
        startBufferSeconds: Double = CloudStartBufferEmitter.defaultStartBufferSeconds,
        chunkSeconds: Double = CloudStartBufferEmitter.defaultChunkSeconds,
        onFirstSound: (@Sendable () -> Void)? = nil,
        yield: @escaping @Sendable (TTSChunk) -> Void
    ) async throws {
        let firstSoundSent = Atomic<Bool>(false)
        let emit: @Sendable (TTSChunk) -> Void = { chunk in
            if firstSoundSent.exchange(true, ordering: .relaxed) == false {
                onFirstSound?()
            }
            yield(chunk)
        }
        let session = try Session(
            source: source, maxDecodedAudioSeconds: maxDecodedAudioSeconds,
            startBufferSeconds: startBufferSeconds, chunkSeconds: chunkSeconds, yield: emit)
        defer { session.close() }
        for try await data in chunks {
            try Task.checkCancellation()
            try session.feed(data)
        }
        try Task.checkCancellation()
        try session.finish()
    }

    private final class Session {
        private static let needMoreInputStatus: OSStatus = 1_936_027_252
        private static let decodeBufferFrames: UInt32 = 4_096
        private static let initialParseBytes = 4_096
        private static let maxID3HeaderBufferBytes = 65_536
        private static let minParseBytes = 512

        private struct QueuedPacket {
            let data: Data
            let description: AudioStreamPacketDescription
        }

        private struct FeederContext {
            let packets: [QueuedPacket]
            var nextIndex: Int = 0
            var activeBytes: UnsafeMutableRawPointer?
            var activeDescription = AudioStreamPacketDescription()
            var isEOF: Bool

            mutating func releaseActive() {
                activeBytes?.deallocate()
                activeBytes = nil
            }
        }

        private let source: String
        private let maxDecodedAudioSeconds: Int64
        private let yield: @Sendable (TTSChunk) -> Void

        private var streamID: AudioFileStreamID?
        private var converter: AudioConverterRef?
        private var sourceFormat: AudioStreamBasicDescription?
        private var magicCookie: Data?
        private var primingToDrop: Int = 0
        private var validFrameLimit: Int?
        private var expectedPacketCount: UInt64?
        private var expectedAudioByteCount: UInt64?
        private var emittedValidFrames: Int = 0
        private var maxFrames: Int64 = 0
        private var receivedBytes: Int = 0
        private var pendingInput = Data()
        private var hasParsedInitial = false
        private var parseFailureStatus: OSStatus?
        private var parsedPacketCount: UInt64 = 0
        private var parsedAudioByteCount: UInt64 = 0
        private var emitter: CloudStartBufferEmitter
        private var recordedFailure: EngineFailure?
        private var outputScratch: [Float] = []

        init(
            source: String, maxDecodedAudioSeconds: Int64, startBufferSeconds: Double,
            chunkSeconds: Double, yield: @escaping @Sendable (TTSChunk) -> Void
        ) throws(EngineFailure) {
            self.source = source
            self.maxDecodedAudioSeconds = maxDecodedAudioSeconds
            self.emitter = CloudStartBufferEmitter(
                startBufferSeconds: startBufferSeconds, chunkSeconds: chunkSeconds)
            self.yield = yield

            var id: AudioFileStreamID?
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            let status = AudioFileStreamOpen(
                selfPtr,
                { clientData, streamID, propertyID, _ in
                    Unmanaged<Session>.fromOpaque(clientData).takeUnretainedValue()
                        .handleProperty(streamID: streamID, propertyID: propertyID)
                },
                { clientData, numberBytes, numberPackets, inputData, packetDescriptions in
                    Unmanaged<Session>.fromOpaque(clientData).takeUnretainedValue()
                        .handlePackets(
                            numberBytes: numberBytes, numberPackets: numberPackets, inputData: inputData,
                            packetDescriptions: packetDescriptions)
                },
                kAudioFileMP3Type,
                &id)
            guard status == noErr, let id else {
                throw Self.failure(
                    code: "tts-decode-failed",
                    message: "could not open mp3 audio stream decoder for \(source)",
                    underlying: "OSStatus \(status)")
            }
            streamID = id
        }

        func feed(_ data: Data) throws(EngineFailure) {
            guard data.isEmpty == false else { return }
            receivedBytes += data.count
            guard parseFailureStatus == nil else { return }
            pendingInput.append(data)
            let threshold =
                hasParsedInitial
                ? Self.minParseBytes
                : Self.id3HeaderLength(in: pendingInput) + Self.initialParseBytes
            guard pendingInput.count >= threshold else { return }
            try parsePendingInput()
        }

        private static func id3HeaderLength(in data: Data) -> Int {
            guard data.count >= 10 else { return 0 }
            let start = data.startIndex
            guard data[start] == 0x49, data[start + 1] == 0x44, data[start + 2] == 0x33 else { return 0 }
            let b6 = data[start + 6]
            let b7 = data[start + 7]
            let b8 = data[start + 8]
            let b9 = data[start + 9]
            guard (b6 | b7 | b8 | b9) & 0x80 == 0 else { return 0 }
            let tagSize = (Int(b6) << 21) | (Int(b7) << 14) | (Int(b8) << 7) | Int(b9)
            let footer = (data[start + 5] & 0x10) != 0 ? 10 : 0
            return min(maxID3HeaderBufferBytes, 10 + tagSize + footer)
        }

        func finish() throws(EngineFailure) {
            if let failure = recordedFailure { throw failure }
            guard receivedBytes > 0 else {
                throw Self.failure(
                    code: "tts-empty-audio",
                    message: "\(source) answered with an empty body where the synthesized audio should be")
            }
            if parseFailureStatus == nil {
                try parsePendingInput()
                if converter != nil, recordedFailure == nil {
                    decodePackets([], isEOF: true)
                }
            }
            if let tail = emitter.finish() { yield(tail) }
            if let failure = recordedFailure { throw failure }
            guard emitter.totalEmittedFrames > 0 else {
                if sourceFormat != nil, parseFailureStatus == nil {
                    throw Self.failure(
                        code: "tts-empty-audio",
                        message: "\(source) answered with a decodable mp3 container holding no "
                            + "audio (\(receivedBytes) bytes, 0 frames)")
                }
                let status = parseFailureStatus ?? kAudioFileStreamError_UnsupportedFileType
                throw Self.failure(
                    code: "tts-decode-failed",
                    message: "\(source) answered with \(receivedBytes) bytes that are not decodable audio "
                        + "(expected a mp3 container)",
                    underlying: "OSStatus \(status)")
            }
            try checkTruncation()
        }

        private func checkTruncation() throws(EngineFailure) {
            if let validFrameLimit {
                if emittedValidFrames < validFrameLimit {
                    throw Self.failure(
                        code: "tts-decode-failed",
                        message: "\(source)'s audio stopped decoding \(emittedValidFrames) samples in — the "
                            + "response is truncated or corrupt",
                        underlying: "OSStatus -39 (expected \(validFrameLimit) frames, got \(emittedValidFrames))")
                }
                return
            }
            if let expectedPacketCount, parsedPacketCount < expectedPacketCount {
                throw Self.failure(
                    code: "tts-decode-failed",
                    message: "\(source)'s audio stopped decoding \(emittedValidFrames) samples in — the "
                        + "response is truncated or corrupt",
                    underlying: "OSStatus -39 (expected \(expectedPacketCount) packets, got \(parsedPacketCount))")
            }
            if let expectedAudioByteCount, parsedAudioByteCount < expectedAudioByteCount {
                throw Self.failure(
                    code: "tts-decode-failed",
                    message: "\(source)'s audio stopped decoding \(emittedValidFrames) samples in — the "
                        + "response is truncated or corrupt",
                    underlying: "OSStatus -39 (expected \(expectedAudioByteCount) bytes, got \(parsedAudioByteCount))")
            }
        }

        func close() {
            if let converter {
                AudioConverterDispose(converter)
                self.converter = nil
            }
            if let streamID {
                AudioFileStreamClose(streamID)
                self.streamID = nil
            }
        }

        private func parsePendingInput() throws(EngineFailure) {
            guard pendingInput.isEmpty == false, let streamID else { return }
            hasParsedInitial = true
            let chunk = pendingInput
            pendingInput.removeAll(keepingCapacity: true)
            let status = chunk.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return noErr }
                return AudioFileStreamParseBytes(streamID, UInt32(raw.count), base, [])
            }
            if let failure = recordedFailure { throw failure }
            guard status == noErr else {
                if sourceFormat == nil, emitter.totalEmittedFrames == 0 {
                    parseFailureStatus = status
                    return
                }
                throw Self.failure(
                    code: "tts-decode-failed",
                    message: "\(source)'s audio stopped decoding \(emittedValidFrames) samples in — the "
                        + "response is truncated or corrupt",
                    underlying: "OSStatus \(status)")
            }
        }

        private func handleProperty(streamID: AudioFileStreamID, propertyID: AudioFileStreamPropertyID) {
            guard recordedFailure == nil else { return }
            switch propertyID {
            case kAudioFileStreamProperty_DataFormat:
                var format = AudioStreamBasicDescription()
                var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                if AudioFileStreamGetProperty(streamID, propertyID, &size, &format) == noErr {
                    sourceFormat = format
                }
            case kAudioFileStreamProperty_MagicCookieData:
                var size: UInt32 = 0
                var writable: DarwinBoolean = false
                if AudioFileStreamGetPropertyInfo(streamID, propertyID, &size, &writable) == noErr, size > 0 {
                    var cookie = Data(count: Int(size))
                    let status = cookie.withUnsafeMutableBytes { raw -> OSStatus in
                        guard let base = raw.baseAddress else { return -1 }
                        return AudioFileStreamGetProperty(streamID, propertyID, &size, base)
                    }
                    if status == noErr { magicCookie = cookie }
                }
            case kAudioFileStreamProperty_PacketTableInfo:
                var table = AudioFilePacketTableInfo()
                var size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
                if AudioFileStreamGetProperty(streamID, propertyID, &size, &table) == noErr {
                    if table.mPrimingFrames > 0 { primingToDrop = Int(table.mPrimingFrames) }
                    if table.mNumberValidFrames > 0 { validFrameLimit = Int(table.mNumberValidFrames) }
                }
            case kAudioFileStreamProperty_AudioDataPacketCount:
                var count: UInt64 = 0
                var size = UInt32(MemoryLayout<UInt64>.size)
                if AudioFileStreamGetProperty(streamID, propertyID, &size, &count) == noErr, count > 0 {
                    expectedPacketCount = count
                }
            case kAudioFileStreamProperty_AudioDataByteCount:
                var count: UInt64 = 0
                var size = UInt32(MemoryLayout<UInt64>.size)
                if AudioFileStreamGetProperty(streamID, propertyID, &size, &count) == noErr, count > 0 {
                    expectedAudioByteCount = count
                }
            case kAudioFileStreamProperty_ReadyToProducePackets:
                prepareConverterIfNeeded()
            default:
                break
            }
        }

        private func prepareConverterIfNeeded() {
            guard converter == nil, recordedFailure == nil, var input = sourceFormat else { return }
            guard input.mSampleRate > 0 else {
                recordedFailure = Self.failure(
                    code: "tts-unsupported-buffer",
                    message: "\(source)'s audio declares a sample rate of \(input.mSampleRate) Hz, which is "
                        + "not a rate it can be played or measured at")
                return
            }
            let channels = input.mChannelsPerFrame
            guard channels >= 1, channels <= 8 else {
                recordedFailure = Self.failure(
                    code: "tts-unsupported-buffer",
                    message: "\(source)'s audio declares channels=\(channels)")
                return
            }
            var output = AudioStreamBasicDescription(
                mSampleRate: input.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4 * channels, mFramesPerPacket: 1, mBytesPerFrame: 4 * channels,
                mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
            var newConverter: AudioConverterRef?
            let status = AudioConverterNew(&input, &output, &newConverter)
            guard status == noErr, let newConverter else {
                recordedFailure = Self.failure(
                    code: "tts-decode-failed",
                    message: "could not create audio converter for \(source)",
                    underlying: "OSStatus \(status)")
                return
            }
            if let cookie = magicCookie, cookie.isEmpty == false {
                _ = cookie.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return noErr }
                    return AudioConverterSetProperty(
                        newConverter, kAudioConverterDecompressionMagicCookie, UInt32(raw.count), base)
                }
            }
            converter = newConverter
            maxFrames = Int64(input.mSampleRate * Double(maxDecodedAudioSeconds))
            outputScratch = [Float](repeating: 0, count: Int(Self.decodeBufferFrames) * Int(channels))
        }

        private func handlePackets(
            numberBytes: UInt32, numberPackets: UInt32, inputData: UnsafeRawPointer,
            packetDescriptions: UnsafePointer<AudioStreamPacketDescription>?
        ) {
            guard recordedFailure == nil, numberPackets > 0 else { return }
            prepareConverterIfNeeded()
            guard converter != nil, let sourceFormat else { return }
            var packets: [QueuedPacket] = []
            packets.reserveCapacity(Int(numberPackets))
            if let packetDescriptions {
                for index in 0..<Int(numberPackets) {
                    let desc = packetDescriptions[index]
                    let start = Int(desc.mStartOffset)
                    let length = Int(desc.mDataByteSize)
                    guard start >= 0, length > 0, start + length <= Int(numberBytes) else { continue }
                    let packetData = Data(bytes: inputData.advanced(by: start), count: length)
                    let normalized = AudioStreamPacketDescription(
                        mStartOffset: 0, mVariableFramesInPacket: desc.mVariableFramesInPacket,
                        mDataByteSize: desc.mDataByteSize)
                    packets.append(QueuedPacket(data: packetData, description: normalized))
                }
            } else if sourceFormat.mBytesPerPacket > 0 {
                let stride = Int(sourceFormat.mBytesPerPacket)
                for index in 0..<Int(numberPackets) {
                    let start = index * stride
                    guard start + stride <= Int(numberBytes) else { break }
                    let packetData = Data(bytes: inputData.advanced(by: start), count: stride)
                    let desc = AudioStreamPacketDescription(
                        mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(stride))
                    packets.append(QueuedPacket(data: packetData, description: desc))
                }
            }
            parsedPacketCount += UInt64(packets.count)
            parsedAudioByteCount += UInt64(numberBytes)
            decodePackets(packets, isEOF: false)
        }

        private func decodePackets(_ packets: [QueuedPacket], isEOF: Bool) {
            guard let converter, let sourceFormat else { return }
            let channels = Int(sourceFormat.mChannelsPerFrame)
            var context = FeederContext(packets: packets, isEOF: isEOF)
            defer { context.releaseActive() }

            while recordedFailure == nil {
                var frameCount = Self.decodeBufferFrames
                let status: OSStatus = outputScratch.withUnsafeMutableBytes { raw in
                    var bufferList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: UInt32(channels),
                            mDataByteSize: UInt32(raw.count),
                            mData: raw.baseAddress))
                    return withUnsafeMutablePointer(to: &context) { ctxPtr in
                        AudioConverterFillComplexBuffer(
                            converter,
                            { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                                guard let inUserData else { return -1 }
                                let ctx = inUserData.assumingMemoryBound(to: FeederContext.self)
                                ctx.pointee.releaseActive()
                                guard ctx.pointee.nextIndex < ctx.pointee.packets.count else {
                                    ioNumberDataPackets.pointee = 0
                                    return ctx.pointee.isEOF ? noErr : Session.needMoreInputStatus
                                }
                                let packet = ctx.pointee.packets[ctx.pointee.nextIndex]
                                ctx.pointee.nextIndex += 1
                                let byteCount = packet.data.count
                                let memory = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 1)
                                packet.data.copyBytes(
                                    to: memory.assumingMemoryBound(to: UInt8.self), count: byteCount)
                                ctx.pointee.activeBytes = memory
                                ctx.pointee.activeDescription = packet.description
                                ioData.pointee.mNumberBuffers = 1
                                ioData.pointee.mBuffers.mData = memory
                                ioData.pointee.mBuffers.mDataByteSize = UInt32(byteCount)
                                ioNumberDataPackets.pointee = 1
                                if let outDataPacketDescription {
                                    outDataPacketDescription.pointee = withUnsafeMutablePointer(
                                        to: &ctx.pointee.activeDescription
                                    ) { $0 }
                                }
                                return noErr
                            },
                            ctxPtr,
                            &frameCount,
                            &bufferList,
                            nil)
                    }
                }
                if frameCount > 0 {
                    consumeDecodedFrames(Int(frameCount), channels: channels, sampleRate: sourceFormat.mSampleRate)
                }
                if status == Self.needMoreInputStatus { break }
                if status != noErr {
                    recordedFailure = Self.failure(
                        code: "tts-decode-failed",
                        message: "\(source)'s audio stopped decoding \(emittedValidFrames) samples in — the "
                            + "response is truncated or corrupt",
                        underlying: "OSStatus \(status)")
                    break
                }
                if frameCount == 0 { break }
            }
        }

        private func consumeDecodedFrames(_ frameCount: Int, channels: Int, sampleRate: Double) {
            var startFrame = 0
            if primingToDrop > 0 {
                let dropped = min(primingToDrop, frameCount)
                primingToDrop -= dropped
                startFrame += dropped
            }
            var usableFrames = frameCount - startFrame
            if let validFrameLimit {
                let remaining = max(0, validFrameLimit - emittedValidFrames)
                usableFrames = min(usableFrames, remaining)
            }
            guard usableFrames > 0 else { return }

            let askedFrames = Int64(emittedValidFrames) + Int64(usableFrames)
            guard askedFrames <= maxFrames else {
                recordedFailure = Self.failure(
                    code: "tts-audio-too-long",
                    message: "\(source) decoded audio exceeds max_frames=\(maxFrames), actual=\(askedFrames);"
                        + " asked for at most \(maxDecodedAudioSeconds) seconds")
                return
            }
            emittedValidFrames += usableFrames

            var mono: [Float] = []
            mono.reserveCapacity(usableFrames)
            if channels == 1 {
                let slice = outputScratch[startFrame..<(startFrame + usableFrames)]
                var allFinite = true
                for sample in slice where !sample.isFinite {
                    allFinite = false
                    break
                }
                if allFinite {
                    mono.append(contentsOf: slice)
                } else {
                    for sample in slice { mono.append(sample.isFinite ? sample : 0) }
                }
            } else {
                let scale = 1 / Float(channels)
                for frame in startFrame..<(startFrame + usableFrames) {
                    let base = frame * channels
                    var sum: Float = 0
                    for channel in 0..<channels {
                        let sample = outputScratch[base + channel]
                        sum += sample.isFinite ? sample : 0
                    }
                    mono.append(sum * scale)
                }
            }
            for chunk in emitter.append(mono, sampleRate: sampleRate) { yield(chunk) }
        }

        private static func failure(code: String, message: String, underlying: String? = nil) -> EngineFailure {
            EngineFailure(module: .tts, kind: .recoverable, code: code, message: message, underlying: underlying)
        }
    }
}
