internal import VikyBridge
import VikyEngineAppleAudio
import VikyEngineCore

struct AudioRefusal: Error {
    enum Reason {
        case staleLease, wrongDevice, staleGraph, other
    }

    let reason: Reason
    let failure: EngineFailure

    static let poisoned = AudioRefusal(
        reason: .other,
        failure: audioFailure(
            "audio-bridge-poisoned", "the Rust audio bridge failed internally; create a new InputArbiter"))
}

struct CapturedChunk: Sendable {
    static let nanosecondsPerSample: UInt64 = 1_000_000_000 / UInt64(SampleClock.sampleRate)

    let chunk: AudioChunk
    let capturedAtNanoseconds: UInt64?

    var endNanoseconds: UInt64? {
        capturedAtNanoseconds.flatMap { Self.captureTime(of: UInt64(chunk.samples.count), after: $0) }
    }

    static func captureTime(of sample: UInt64, after start: UInt64) -> UInt64? {
        let (elapsed, isTooLong) = sample.multipliedReportingOverflow(by: nanosecondsPerSample)
        let (time, isTooLate) = start.addingReportingOverflow(elapsed)
        return isTooLong || isTooLate ? nil : time
    }
}

struct AdmittedAudio: Sendable {
    var chunks: [CapturedChunk] = []
    var lostSamples: UInt64 = 0
    var events: [ActivationEvent] = []
}

enum ActivationEvent: Sendable {
    case level(dbfs: Float)
    case started(atSample: Int64, preRoll: AudioChunk?)
    case audio(AudioChunk)
    case ended(atSample: Int64, cause: SpeechEndCause)
}

extension InputArbiter {
    func acquire(_ deviceUID: String, owner: UInt64) throws(AudioRefusal) -> UInt64 {
        var lease: UInt64 = 0
        try audioReply { reply in
            withBridgeText(deviceUID) { ve_audio_acquire(handle, $0, owner, &lease, reply) }
        }
        return lease
    }

    func rebind(_ lease: inout UInt64, to deviceUID: String, activator: SpeechActivator?) throws(AudioRefusal) {
        var rebound: UInt64 = 0
        defer { if rebound != 0 { lease = rebound } }
        let previous = lease
        try audioReply { reply in
            withBridgeText(deviceUID) {
                ve_audio_rebind(handle, previous, activator?.handle ?? 0, $0, &rebound, reply)
            }
        }
    }

    func pause(_ lease: UInt64, atNanoseconds nanoseconds: UInt64, paused: Bool) throws(AudioRefusal) {
        try audioReply { ve_audio_pause(handle, lease, nanoseconds, paused ? 1 : 0, $0) }
    }

    func admit(
        _ packet: TimestampedInputPacket, lease: UInt64, activator: SpeechActivator?
    ) throws(AudioRefusal) -> AdmittedAudio {
        try audioReply { reply in
            packet.samples.withUnsafeBufferPointer { samples in
                withBridgeText(packet.deviceUID) { device in
                    var record = VeAudioPacket()
                    record.device = device
                    record.samples = VeSamples(data: samples.baseAddress, count: UInt64(samples.count))
                    record.graph_epoch = packet.graphEpoch
                    record.start_sample = packet.startSample
                    if let captured = packet.captureNanoseconds {
                        record.has_capture_time = 1
                        record.captured_at_nanoseconds = captured
                    }
                    return ve_audio_admit(handle, lease, activator?.handle ?? 0, &record, reply)
                }
            }
        } read: { reply in
            let segments = UnsafeBufferPointer(start: reply.segments, count: Int(reply.segment_count))
            return AdmittedAudio(
                chunks: activator == nil ? segments.map { packet.chunk($0) } : [],
                lostSamples: segments.reduce(0) { $0 + $1.lost_samples },
                events: ActivationEvent.copy(reply))
        }
    }

    func revoke(_ lease: UInt64) {
        _ = ve_audio_revoke(handle, lease)
    }

    func release(_ lease: UInt64) {
        _ = ve_audio_release(handle, lease)
    }
}

final class SpeechActivator: Sendable {
    let handle: UInt64

    init(policy: ActivationPolicy, budget: AudioSampleBudget) throws(EngineFailure) {
        try policy.validate()
        var record = VeAudioActivation()
        record.speech_threshold_dbfs = policy.speechThresholdDBFS
        record.window_samples = UInt32(policy.windowSamples)
        record.attack_samples = UInt64(policy.attackSamples)
        record.hangover_samples = UInt64(policy.hangoverSamples)
        record.pre_roll_samples = UInt64(policy.preRollSamples)
        var handle: UInt64 = 0
        do throws(AudioRefusal) {
            try audioReply { ve_audio_activator_create(budget.handle, &record, &handle, $0) }
        } catch {
            throw error.failure
        }
        self.handle = handle
    }

    deinit {
        _ = ve_audio_activator_close(handle)
    }

    func arm(_ lease: UInt64, atNanoseconds nanoseconds: UInt64) throws(AudioRefusal) {
        try audioReply { ve_audio_activator_arm(handle, lease, nanoseconds, $0) }
    }

    func stop() { end(VE_AUDIO_END_STOPPED) }

    func disarm() { end(VE_AUDIO_END_DISARMED) }

    func drained() {
        _ = ve_audio_activator_drained(handle)
    }

    func clearPreRoll() {
        _ = ve_audio_activator_clear_pre_roll(handle)
    }

    private func end(_ cause: UInt32) {
        try? audioReply { ve_audio_activator_end(handle, cause, $0) }
    }
}

extension ActivationEvent {
    fileprivate static func copy(_ reply: VeAudioReply) -> [ActivationEvent] {
        UnsafeBufferPointer(start: reply.events, count: Int(reply.event_count)).map { ActivationEvent($0) }
    }

    private init(_ record: VeAudioEvent) {
        switch record.tag {
        case VE_AUDIO_EVENT_LEVEL: self = .level(dbfs: record.dbfs)
        case VE_AUDIO_EVENT_STARTED: self = .started(atSample: record.at_sample, preRoll: record.chunk)
        case VE_AUDIO_EVENT_AUDIO:
            guard let chunk = record.chunk else {
                preconditionFailure("the Rust bridge returned an audio event without samples")
            }
            self = .audio(chunk)
        case VE_AUDIO_EVENT_ENDED:
            self = .ended(atSample: record.at_sample, cause: SpeechEndCause(bridgeTag: record.end_cause))
        default: unknownTag(record.tag, "activation event")
        }
    }
}

extension SpeechEndCause {
    fileprivate init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_AUDIO_END_SILENCE: self = .silence
        case VE_AUDIO_END_STOPPED: self = .stopped
        case VE_AUDIO_END_DISARMED: self = .disarmed
        default: unknownTag(bridgeTag, "speech end cause")
        }
    }
}

extension VeAudioEvent {
    fileprivate var chunk: AudioChunk? {
        guard samples.count > 0 else { return nil }
        let samples = UnsafeBufferPointer(start: samples.data, count: Int(samples.count))
        return AudioChunk(samples: Array(samples), startSample: samples_start)
    }
}

extension TimestampedInputPacket {
    fileprivate func chunk(_ segment: VeAudioSegment) -> CapturedChunk {
        let range = Int(segment.offset)..<Int(segment.offset + segment.count)
        let kept = range == samples.indices ? samples : Array(samples[range])
        return CapturedChunk(
            chunk: AudioChunk(samples: kept, startSample: segment.start_sample),
            capturedAtNanoseconds: captureNanoseconds.flatMap {
                CapturedChunk.captureTime(of: segment.offset, after: $0)
            })
    }
}

extension AudioRefusal {
    fileprivate init(_ reply: VeAudioReply) {
        reason =
            switch reply.refusal {
            case VE_AUDIO_REFUSAL_STALE_LEASE: .staleLease
            case VE_AUDIO_REFUSAL_WRONG_DEVICE: .wrongDevice
            case VE_AUDIO_REFUSAL_STALE_GRAPH: .staleGraph
            default: .other
            }
        failure = audioFailure(reply.refusal_code.required, reply.refusal_message.required)
    }
}

func audioFailure(_ code: String, _ message: String) -> EngineFailure {
    EngineFailure(module: .audioInput, kind: .recoverable, code: code, message: message)
}

func requireAudioBridge(abiRevision: UInt32 = VE_ABI_REVISION) throws(EngineFailure) {
    guard ve_abi() == abiRevision else {
        throw EngineFailure(
            module: .audioInput, kind: .fatal, code: "bridge-abi-mismatch",
            message: "VikyRust expects bridge ABI \(abiRevision) but the linked archive provides "
                + "\(ve_abi()); rebuild it with scripts/build-rust-bridge.sh")
    }
}

func audioReply(_ call: (UnsafeMutablePointer<VeAudioReply>) -> Int32) throws(AudioRefusal) {
    try audioReply(call, read: { _ in })
}

func audioReply<Value>(
    _ call: (UnsafeMutablePointer<VeAudioReply>) -> Int32, read: (VeAudioReply) -> Value
) throws(AudioRefusal) -> Value {
    var reply = VeAudioReply()
    defer { ve_audio_reply_release(&reply) }
    switch call(&reply) {
    case VE_STATUS_OK: return read(reply)
    case VE_AUDIO_STATUS_REFUSED: throw AudioRefusal(reply)
    case VE_STATUS_POISONED: throw AudioRefusal.poisoned
    case let status: preconditionFailure("the Rust bridge refused an audio call with status \(status)")
    }
}

private func withBridgeText(_ text: String, _ body: (VeText) -> Int32) -> Int32 {
    var text = text
    return text.withUTF8 { bytes in
        body(VeText(data: bytes.baseAddress, count: UInt64(bytes.count), present: 1, reserved: 0))
    }
}
