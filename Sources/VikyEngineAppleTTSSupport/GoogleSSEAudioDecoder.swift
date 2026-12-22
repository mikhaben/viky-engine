import Foundation
import Synchronization
import VikyEngineCore

package enum GoogleSSEAudioDecoder {
    private static let defaultSampleRate = 24_000
    private static let supportedChannelRange = 1...8
    private static let maxDecodedAudioSeconds: Int64 = 40 * 60

    package static func decode(
        _ chunks: AsyncThrowingStream<Data, any Error>,
        contentType: String?,
        startBufferSeconds: Double = StartBufferEmitter.defaultStartBufferSeconds,
        chunkSeconds: Double = StartBufferEmitter.defaultChunkSeconds,
        onFirstSound: (@Sendable () -> Void)? = nil,
        onScanBytes: (@Sendable (Int) -> Void)? = nil,
        decodeJSONFallback: @Sendable (Data) async throws -> TTSChunk,
        yield: @escaping @Sendable (TTSChunk) -> Void
    ) async throws {
        let firstSoundSent = Atomic<Bool>(false)
        let emit: @Sendable (TTSChunk) -> Void = { chunk in
            if firstSoundSent.exchange(true, ordering: .relaxed) == false {
                onFirstSound?()
            }
            yield(chunk)
        }
        var mode: StreamMode = Self.initialMode(contentType: contentType)
        var sniffBuffer = Data()
        var jsonBuffer = Data()
        var parser = SSEParser(
            startBufferSeconds: startBufferSeconds, chunkSeconds: chunkSeconds,
            onScanBytes: onScanBytes, yield: emit)
        var receivedBytes = 0

        for try await chunk in chunks {
            try Task.checkCancellation()
            guard chunk.isEmpty == false else { continue }
            receivedBytes += chunk.count

            if case .undecided = mode {
                sniffBuffer.append(chunk)
                if let firstByte = sniffBuffer.first(where: { !Self.isASCIIWhitespace($0) }) {
                    if firstByte == UInt8(ascii: "{") || firstByte == UInt8(ascii: "[") {
                        mode = .json
                        jsonBuffer.append(sniffBuffer)
                    } else {
                        mode = .sse
                        try await parser.feed(sniffBuffer)
                    }
                    sniffBuffer.removeAll(keepingCapacity: false)
                }
                continue
            }

            switch mode {
            case .undecided:
                break
            case .json:
                jsonBuffer.append(chunk)
            case .sse:
                try await parser.feed(chunk)
            }
        }
        try Task.checkCancellation()

        if receivedBytes == 0 {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-empty-audio",
                message: "Google answered with an empty body where the synthesized audio should be")
        }

        switch mode {
        case .undecided:
            let chunk = try await decodeJSONFallback(sniffBuffer)
            emit(chunk)
        case .json:
            let chunk = try await decodeJSONFallback(jsonBuffer)
            emit(chunk)
        case .sse:
            try await parser.finish(decodeJSONFallback: decodeJSONFallback)
        }
    }

    private enum StreamMode {
        case undecided
        case sse
        case json
    }

    private static func initialMode(contentType: String?) -> StreamMode {
        guard let contentType = contentType?.lowercased() else { return .undecided }
        if contentType.contains("text/event-stream") { return .sse }
        if contentType.contains("application/json") { return .json }
        return .undecided
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private struct SSEParser {
        private struct AudioDelta: Decodable {
            let type: String?
            let data: String?
            let mimeType: String?
            let sampleRate: Int?
            let channels: Int?

            enum CodingKeys: String, CodingKey {
                case type, data, channels
                case mimeType = "mime_type"
                case sampleRate = "sample_rate"
            }
        }

        private struct EventError: Decodable {
            let message: String?
        }

        private struct EventEnvelope: Decodable {
            let eventType: String?
            let delta: AudioDelta?
            let error: EventError?

            enum CodingKeys: String, CodingKey {
                case delta, error
                case eventType = "event_type"
            }
        }

        private let onScanBytes: (@Sendable (Int) -> Void)?
        private let yield: @Sendable (TTSChunk) -> Void
        private var emitter: StartBufferEmitter
        private var lineBuffer = Data()
        private var readOffset = 0
        private var dataLines: [String] = []
        private var stickyMime = ""
        private var stickySampleRate: Int?
        private var stickyChannels: Int?
        private var pcmCarry = Data()
        private var containerData = Data()
        private var containerExtension: String?
        private var totalFrames: Int64 = 0
        private var sawAudioDelta = false
        private var fallbackPayload: Data?
        private var firstPayload: Data?

        init(
            startBufferSeconds: Double,
            chunkSeconds: Double,
            onScanBytes: (@Sendable (Int) -> Void)? = nil,
            yield: @escaping @Sendable (TTSChunk) -> Void
        ) {
            self.emitter = StartBufferEmitter(
                startBufferSeconds: startBufferSeconds, chunkSeconds: chunkSeconds)
            self.onScanBytes = onScanBytes
            self.yield = yield
        }

        mutating func feed(_ chunk: Data) async throws {
            let searchStart = lineBuffer.count
            lineBuffer.append(chunk)
            var scan = lineBuffer.index(lineBuffer.startIndex, offsetBy: max(readOffset, searchStart))
            onScanBytes?(lineBuffer.distance(from: scan, to: lineBuffer.endIndex))
            while let newline = lineBuffer[scan...].firstIndex(of: 0x0A) {
                let lineStart = lineBuffer.index(lineBuffer.startIndex, offsetBy: readOffset)
                var lineBytes = lineBuffer[lineStart..<newline]
                if lineBytes.last == 0x0D {
                    lineBytes = lineBytes.dropLast()
                }
                let line = String(decoding: lineBytes, as: UTF8.self)
                readOffset = lineBuffer.distance(from: lineBuffer.startIndex, to: newline) + 1
                scan = lineBuffer.index(after: newline)
                try await processLine(line)
            }
            if readOffset == lineBuffer.count {
                lineBuffer.removeAll(keepingCapacity: true)
                readOffset = 0
            } else if readOffset >= 65_536 && readOffset * 2 >= lineBuffer.count {
                lineBuffer.removeFirst(readOffset)
                readOffset = 0
            }
        }

        mutating func finish(decodeJSONFallback: @Sendable (Data) async throws -> TTSChunk) async throws {
            if readOffset < lineBuffer.count {
                let start = lineBuffer.index(lineBuffer.startIndex, offsetBy: readOffset)
                var tail = lineBuffer[start...]
                if tail.last == 0x0D { tail = tail.dropLast() }
                let line = String(decoding: tail, as: UTF8.self)
                lineBuffer.removeAll(keepingCapacity: false)
                readOffset = 0
                try await processLine(line)
            }
            try await flushEvent()

            if let ext = containerExtension, containerData.isEmpty == false {
                let decoded = try await AudioBytesDecoder.decode(
                    containerData, fileExtension: ext, source: "Google")
                yield(TTSChunk(samples: decoded.samples, sampleRate: decoded.sampleRate))
                return
            }

            if let tail = emitter.finish() {
                yield(tail)
            }

            if emitter.totalEmittedFrames > 0 {
                return
            }

            if let fallbackPayload {
                let chunk = try await decodeJSONFallback(fallbackPayload)
                yield(chunk)
                return
            }

            if sawAudioDelta {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-empty-audio",
                    message: "Google's audio stream carried less than one complete frame of 16-bit PCM")
            }

            if firstPayload == nil {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "bad-response",
                    message: "Google answered 2xx with a stream that carried no Interactions events")
            }

            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-no-audio",
                message: "Google answered 2xx but the stream carried no audio deltas")
        }

        private mutating func processLine(_ line: String) async throws {
            if line.isEmpty {
                try await flushEvent()
                return
            }
            if line.hasPrefix(":") { return }
            if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.first == " " { value = value.dropFirst() }
                dataLines.append(String(value))
            }
        }

        private mutating func flushEvent() async throws {
            guard dataLines.isEmpty == false else { return }
            let joined = dataLines.joined(separator: "\n")
            dataLines.removeAll(keepingCapacity: true)
            let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false, trimmed != "[DONE]" else { return }

            let payload = Data(trimmed.utf8)
            if firstPayload == nil { firstPayload = payload }

            guard let event = try? JSONDecoder().decode(EventEnvelope.self, from: payload) else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "bad-response",
                    message: "Google answered 2xx with a stream event that is not valid Interactions JSON")
            }
            if let error = event.error {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-failed",
                    message: error.message ?? "Google reported an error while streaming speech")
            }
            guard let delta = event.delta, delta.type == "audio", let base64 = delta.data else {
                if trimmed.contains("\"steps\"") || trimmed.contains("\"output_audio\"") {
                    fallbackPayload = payload
                }
                return
            }

            sawAudioDelta = true
            guard let bytes = Data(base64Encoded: base64), bytes.isEmpty == false else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-empty-audio",
                    message: "Google's audio delta carried \(base64.isEmpty ? "an empty" : "an undecodable")"
                        + " base64 payload")
            }

            if let mime = delta.mimeType, mime.isEmpty == false { stickyMime = mime.lowercased() }
            if let rate = delta.sampleRate { stickySampleRate = rate }
            if let channels = delta.channels { stickyChannels = channels }

            let mime = stickyMime
            let isRawPCM = mime.isEmpty || mime.contains("l16") || mime.contains("pcm")
            if isRawPCM == false {
                containerExtension = Self.containerExtension(forMIME: mime)
                containerData.append(bytes)
                return
            }

            let channels = stickyChannels ?? 1
            guard GoogleSSEAudioDecoder.supportedChannelRange.contains(channels) else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-unsupported-buffer",
                    message: "Google's audio delta declares channels=\(channels); this decoder reads "
                        + "\(GoogleSSEAudioDecoder.supportedChannelRange.lowerBound)–"
                        + "\(GoogleSSEAudioDecoder.supportedChannelRange.upperBound)")
            }
            let rate = stickySampleRate ?? Self.sampleRate(in: mime) ?? GoogleSSEAudioDecoder.defaultSampleRate
            guard rate > 0 else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-unsupported-buffer",
                    message: "Google's audio delta declares sample_rate=\(rate), which is not a rate its "
                        + "audio can be played or measured at")
            }

            pcmCarry.append(bytes)
            let frameBytes = channels * 2
            let completeBytes = pcmCarry.count - (pcmCarry.count % frameBytes)
            guard completeBytes > 0 else { return }

            let samples = Self.decodePCM16LE(pcmCarry.prefix(completeBytes), channels: channels)
            pcmCarry.removeFirst(completeBytes)

            let maxFrames = Int64(Double(rate) * Double(GoogleSSEAudioDecoder.maxDecodedAudioSeconds))
            let askedFrames = totalFrames + Int64(samples.count)
            guard askedFrames <= maxFrames else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-audio-too-long",
                    message: "Google decoded audio exceeds max_frames=\(maxFrames), actual=\(askedFrames);"
                        + " asked for at most \(GoogleSSEAudioDecoder.maxDecodedAudioSeconds) seconds")
            }
            totalFrames = askedFrames

            for chunk in emitter.append(samples, sampleRate: Double(rate)) {
                yield(chunk)
            }
        }

        private static func decodePCM16LE(_ data: Data, channels: Int) -> [Float] {
            let frameBytes = channels * 2
            let frames = data.count / frameBytes
            var samples = [Float](repeating: 0, count: frames)
            let scale = 1 / Float(32_767)
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels {
                    let offset = data.startIndex + frame * frameBytes + channel * 2
                    let low = UInt16(data[offset])
                    let high = UInt16(data[offset + 1]) << 8
                    let value = Int16(bitPattern: low | high)
                    sum += value == Int16.min ? -1 : Float(value) * scale
                }
                samples[frame] = sum / Float(channels)
            }
            return samples
        }

        private static func sampleRate(in mime: String) -> Int? {
            for component in mime.split(separator: ";") {
                let parts = component.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                    parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "rate"
                else { continue }
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
            return nil
        }

        private static func containerExtension(forMIME mime: String) -> String {
            if mime.contains("mpeg") || mime.contains("mp3") { return "mp3" }
            if mime.contains("aac") || mime.contains("mp4") { return "m4a" }
            if mime.contains("ogg") || mime.contains("opus") { return "ogg" }
            if mime.contains("flac") { return "flac" }
            return "wav"
        }
    }
}
