import Testing
import VikyBridge
import VikyEngineCore
import VikyRust

struct BridgeTests {
    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases, [true, false])
    func captureOnlyRetainsTheSameSamplesUntilTheNextTurn(_ backend: Backend, retainAudio: Bool) async throws {
        let host = try backend.makeHost(retainAudio: retainAudio)
        var events = await host.events().makeAsyncIterator()

        await host.send(.startTurn(origin: .human, transcribe: false))
        await host.pushAudio(pcm)
        let capture = await readEvents(&events, through: isCaptureLevel)
        #expect(capture == started(1, origin: .human) + [.audioLevel(rms: 0.5, peak: 0.5, source: .capture)])

        await host.send(.stopTurn)
        let stopped = await readEvents(&events) { $0 == .sessionState(.idle) }
        #expect(stopped.map(withoutTiming) == [emptyFinal(1), .sessionState(.idle)])

        let expectedAudio = retainAudio ? pcm : nil
        #expect(await host.takeAudio(1) == expectedAudio)
        #expect(await host.takeAudio(1) == expectedAudio)
        #expect(await host.takeAudio(2) == nil)

        await host.send(.startTurn(origin: .api, transcribe: false))
        #expect(await host.takeAudio(1) == nil)

        async let firstShutdown: Void = host.shutdown()
        async let secondShutdown: Void = host.shutdown()
        _ = await (firstShutdown, secondShutdown)

        let closedTrace =
            started(2, origin: .api) + [
                .turnCancelled(turn: 2, reason: .user, verdict: nil),
                .sessionState(.idle),
            ]
        #expect(await readEvents(&events) == closedTrace)
        await host.send(.startTurn(origin: .human, transcribe: false))
        var closed = await host.events().makeAsyncIterator()
        #expect(await closed.next() == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases, GateCase.allCases)
    func captureOnlyUsesTheSampleGates(_ backend: Backend, gate: GateCase) async throws {
        let host = try backend.makeHost(retainAudio: true)
        var events = await host.events().makeAsyncIterator()

        await host.send(.startTurn(origin: .human, transcribe: false))
        await host.pushAudio(Array(repeating: gate.amplitude, count: gate.sampleCount))
        #expect(
            await readEvents(&events, through: isCaptureLevel)
                == started(1, origin: .human)
                + [.audioLevel(rms: gate.amplitude, peak: gate.amplitude, source: .capture)])
        await host.send(.stopTurn)
        await host.shutdown()
        let stopped = await readEvents(&events).map(withoutTiming)

        #expect(stopped.count == 2)
        #expect(stopped.last == .sessionState(.idle))
        let terminal = try #require(stopped.first)
        switch gate {
        case .atMinimum:
            #expect(terminal == emptyFinal(1))
        case .shortAndSilent:
            #expect(
                terminal == .turnCancelled(turn: 1, reason: .policy, verdict: .tooShort(seconds: 0.1, minimum: 0.3)))
        case .silent:
            guard case .turnCancelled(1, .policy, .tooQuiet(let peak, let floor)?) = terminal else {
                Issue.record("Expected a silence verdict for turn 1, received \(terminal)")
                return
            }
            #expect(abs(peak - (-140)) < 0.000_001)
            #expect(floor == -45)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases, ProviderEnding.allCases)
    func earlyProviderEndLetsTheHostRecordAgain(_ backend: Backend, ending: ProviderEnding) async throws {
        let host = try backend.makeHost(retainAudio: true, stt: EarlyEndingSTT(error: ending.error))
        var events = await host.events().makeAsyncIterator()

        await host.send(.startTurn(origin: .human, transcribe: true))
        let preview = EngineEvent.sttPartial(turn: 1, text: "ready", state: .preview, language: nil)
        let opened = await readEvents(&events) { $0 == preview }
        #expect(opened == started(1, origin: .human) + [preview])
        await host.pushAudio(pcm)
        let captured = await readEvents(&events, through: isCaptureLevel)
        #expect(captured == [.audioLevel(rms: 0.5, peak: 0.5, source: .capture)])
        #expect(await host.takeAudio(1) == nil)

        await host.send(.stopTurn)
        let stopped = await readEvents(&events) { $0 == .sessionState(.idle) }
        let settlement = stopped.first == .sessionState(.transcribing) ? stopped.dropFirst() : stopped[...]
        #expect(settlement.count == 2)
        #expect(settlement.last == .sessionState(.idle))
        if case .turnFailed(let turn, let failure, _)? = settlement.first {
            #expect(turn == 1)
            #expect(failure.module == .stt)
            #expect(failure.kind == .recoverable)
            #expect(failure.code == ending.code)
            if ending == .failure { #expect(failure == ProviderEnding.refusal) }
        } else {
            Issue.record("Expected turn 1 to fail with \(ending.code), received \(stopped)")
        }
        #expect(await host.takeAudio(1) == pcm)

        let successorPCM = Array(pcm.reversed())
        await host.send(.startTurn(origin: .api, transcribe: false))
        await host.pushAudio(successorPCM)
        #expect(
            await readEvents(&events, through: isCaptureLevel)
                == started(2, origin: .api) + [.audioLevel(rms: 0.5, peak: 0.5, source: .capture)])
        await host.send(.stopTurn)
        await host.shutdown()

        #expect(await readEvents(&events).map(withoutTiming) == [emptyFinal(2), .sessionState(.idle)])
        #expect(await host.takeAudio(1) == nil)
        #expect(await host.takeAudio(2) == successorPCM)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func fatalProviderFailureEndsTheLiveTurnAndClosesItsStream(_ backend: Backend) async throws {
        let failure = EngineFailure(
            module: .stt, kind: .fatal, code: "decoder-dead", message: "Synthetic decoder failure")
        let host = try backend.makeHost(retainAudio: false, stt: EarlyEndingSTT(error: failure))
        var events = await host.events().makeAsyncIterator()

        await host.send(.startTurn(origin: .human, transcribe: true))
        let expected =
            started(1, origin: .human) + [
                .sttPartial(turn: 1, text: "ready", state: .preview, language: nil),
                .turnFailed(turn: 1, failure: failure, timing: TurnTiming()),
                .sessionState(.idle),
                .engineError(failure: failure),
                .sessionState(.error),
            ]
        #expect(await readEvents(&events).map(withoutTiming) == expected)
        await host.shutdown()
    }

    @Test(arguments: [VE_ABI_REVISION - 1, VE_ABI_REVISION + 1])
    func incompatibleABICreatesNeitherHandleNorBatch(_ revision: UInt32) {
        #expect(ve_abi() == VE_ABI_REVISION)
        var config = bridgeConfig()
        config.abi_revision = revision
        var handle = UInt64.max
        var batch = VeBatch()
        defer { ve_release(&batch) }

        let status = ve_create(&config, &handle, &batch)
        defer {
            if status == VE_STATUS_OK { _ = ve_close(handle) }
        }
        #expect(status == VE_STATUS_INCOMPATIBLE_ABI)
        #expect(handle == 0)
        expectEmpty(batch)
    }

    @Test func malformedSpansAndTagsLeaveTheSessionUsable() throws {
        let handle = try createHandle(bridgeConfig())
        defer { _ = ve_close(handle) }

        var audio = bridgeInput(VE_INPUT_AUDIO)
        let sample: Float = 0.5
        try withUnsafePointer(to: sample) { aligned in
            let misaligned = UnsafePointer<Float>(bitPattern: UInt(bitPattern: aligned) + 1)
            for samples in [
                VeSamples(data: nil, count: 1),
                VeSamples(data: misaligned, count: 1),
                VeSamples(data: aligned, count: UInt64.max),
            ] {
                audio.samples = samples
                try expectEmptyStep(handle, audio, status: VE_STATUS_INVALID_INPUT)
            }
        }

        let invalidUTF8: [UInt8] = [0xFF]
        try withFailureInput(bytes: invalidUTF8, operation: 0) { input in
            try expectEmptyStep(handle, input, status: VE_STATUS_INVALID_INPUT)
        }
        for tag in [0, VE_INPUT_CONFIGURE, VE_INPUT_STT_FAILED] {
            try expectEmptyStep(handle, bridgeInput(tag), status: VE_STATUS_INVALID_INPUT)
        }

        try withStep(handle, startInput()) { batch in
            let effects = try bridgeEffects(in: batch)
            #expect(effects.contains { $0.tag == VE_EFFECT_START_CAPTURE })
            let event = try #require(effects.compactMap(\.event).first?.pointee)
            #expect(event.tag == VE_EVENT_TURN_STARTED)
            #expect(event.turn == 1)
        }
    }

    @Test(arguments: ProviderEnding.allCases)
    func abiParksAnEarlyEndAndDiscardsALateEndFromThePreviousTurn(_ ending: ProviderEnding) throws {
        let handle = try createHandle(bridgeConfig(streaming: true))
        defer { _ = ve_close(handle) }

        let first = try startStreaming(on: handle)
        try admitPCM(on: handle, capture: first.capture)

        switch ending {
        case .failure:
            try withFailureInput(bytes: Array(ending.code.utf8), operation: first.stt) { input in
                try expectEmptyStep(handle, input)
            }
        case .missingFinal, .providerCancellation:
            let tag = ending == .missingFinal ? VE_INPUT_STT_ENDED : VE_INPUT_STT_CANCELLED
            try expectEmptyStep(handle, bridgeInput(tag, operation: first.stt))
        }
        try stopAndExpectFailure(on: handle, turn: 1, code: ending.code)

        let second = try startStreaming(on: handle)
        #expect(second.stt != first.stt)
        try expectEmptyStep(handle, bridgeInput(VE_INPUT_STT_ENDED, operation: first.stt))
        try withTranscriptInput(state: VE_TRANSCRIPT_FINAL, operation: first.stt) { input in
            try expectEmptyStep(handle, input)
        }
        try withTranscriptInput(state: VE_TRANSCRIPT_PREVIEW, operation: second.stt) { input in
            try withStep(handle, input) { batch in
                let emitted = try bridgeEffects(in: batch).compactMap(\.event)
                #expect(emitted.count == 1)
                #expect(emitted.first?.pointee.tag == VE_EVENT_STT_PARTIAL)
                #expect(emitted.first?.pointee.turn == 2)
            }
        }
        try admitPCM(on: handle, capture: second.capture)
        try expectEmptyStep(handle, bridgeInput(VE_INPUT_STT_ENDED, operation: second.stt))
        try stopAndExpectFailure(on: handle, turn: 2, code: "stt-no-final")
    }

    @Test func shutdownAndCloseRefuseTheOldHandleEvenAfterCreatingAnotherSession() throws {
        let handle = try createHandle(bridgeConfig())
        defer { _ = ve_close(handle) }

        try withStep(handle, bridgeInput(VE_INPUT_SHUTDOWN)) { batch in
            let effects = try bridgeEffects(in: batch)
            #expect(effects.last?.tag == VE_EFFECT_FINISH_EVENTS)
        }
        try expectEmptyStep(handle, startInput(), status: VE_STATUS_CLOSED)
        #expect(ve_close(handle) == VE_STATUS_OK)
        #expect(ve_close(handle) == VE_STATUS_STALE_HANDLE)

        let successor = try createHandle(bridgeConfig())
        defer { _ = ve_close(successor) }
        #expect(successor != handle)
        try expectEmptyStep(handle, startInput(), status: VE_STATUS_STALE_HANDLE)
        var start = startInput()
        var batch = VeBatch()
        defer { ve_release(&batch) }
        let status = ve_step(successor, &start, &batch)
        try #require(status == VE_STATUS_OK)
        let effects = try bridgeEffects(in: batch)
        #expect(effects.contains { $0.tag == VE_EFFECT_START_CAPTURE })
        ve_release(&batch)
        expectEmpty(batch)
        ve_release(&batch)
        expectEmpty(batch)
    }
}

enum Backend: CaseIterable, Sendable {
    case swift, rust

    fileprivate func makeHost(retainAudio: Bool, stt: (any STTEngine)? = nil) throws(EngineFailure) -> Host {
        var policy = SessionPolicy()
        policy.retainTakeAudio = retainAudio
        policy.maxTakeSeconds = 0
        policy.sttTimeoutSeconds = 0
        let modules = EngineModules(audio: NullAudioInput(), stt: stt)
        switch self {
        case .swift:
            let session = try EngineSession(modules: modules, policy: policy)
            return Host(
                events: { await session.events() },
                send: { await session.send($0) },
                pushAudio: { await session.pushAudio($0) },
                takeAudio: { await session.takeAudio(for: $0) },
                shutdown: { await session.shutdown() })
        case .rust:
            let session = try RustSession(modules: modules, policy: policy)
            return Host(
                events: { await session.events() },
                send: { await session.send($0) },
                pushAudio: { await session.pushAudio($0) },
                takeAudio: { await session.takeAudio(for: $0) },
                shutdown: { await session.shutdown() })
        }
    }
}

private struct Host: Sendable {
    let events: @Sendable () async -> AsyncStream<EngineEvent>
    let send: @Sendable (EngineCommand) async -> Void
    let pushAudio: @Sendable ([Float]) async -> Void
    let takeAudio: @Sendable (TurnID) async -> [Float]?
    let shutdown: @Sendable () async -> Void
}

enum GateCase: CaseIterable, Sendable {
    case atMinimum, shortAndSilent, silent

    var sampleCount: Int {
        switch self {
        case .atMinimum: 4_800
        case .shortAndSilent: 1_600
        case .silent: 16_000
        }
    }

    var amplitude: Float { self == .atMinimum ? 0.5 : 0 }
}

enum ProviderEnding: CaseIterable, Sendable {
    case failure, missingFinal, providerCancellation

    var code: String {
        switch self {
        case .failure: Self.refusal.code
        case .missingFinal: "stt-no-final"
        case .providerCancellation: "stt-cancelled"
        }
    }

    static let refusal = EngineFailure(
        module: .stt, kind: .recoverable, code: "http-401", message: "Synthetic refusal")

    var error: (any Error)? {
        switch self {
        case .failure: Self.refusal
        case .missingFinal: nil
        case .providerCancellation: CancellationError()
        }
    }
}

private struct EarlyEndingSTT: STTEngine {
    let error: (any Error)?
    let id = ModuleID(rawValue: "early-ending")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let (results, continuation) = AsyncThrowingStream<STTResult, Error>.makeStream()
        continuation.yield(STTResult(text: "ready", state: .preview))
        continuation.finish(throwing: error)
        return results
    }
}

private let pcm: [Float] = (0..<16_000).map { $0.isMultiple(of: 2) ? 0.5 : -0.5 }

private func started(_ turn: TurnID, origin: TurnOrigin) -> [EngineEvent] {
    [.turnStarted(turn: turn, origin: origin), .sessionState(.capturing)]
}

private func emptyFinal(_ turn: TurnID) -> EngineEvent {
    .turnCompleted(turn: turn, transcript: STTResult(text: "", state: .final), timing: TurnTiming())
}

private func withoutTiming(_ event: EngineEvent) -> EngineEvent {
    switch event {
    case .turnCompleted(let turn, let transcript, _):
        .turnCompleted(turn: turn, transcript: transcript, timing: TurnTiming())
    case .turnFailed(let turn, let failure, _):
        .turnFailed(turn: turn, failure: failure, timing: TurnTiming())
    default:
        event
    }
}

private func isCaptureLevel(_ event: EngineEvent) -> Bool {
    if case .audioLevel(_, _, .capture) = event { return true }
    return false
}

private func readEvents(
    _ events: inout AsyncStream<EngineEvent>.AsyncIterator, through end: (EngineEvent) -> Bool = { _ in false }
) async -> [EngineEvent] {
    var received: [EngineEvent] = []
    while let event = await events.next() {
        received.append(event)
        if end(event) { break }
    }
    return received
}

private func bridgeConfig(streaming: Bool = false) -> VeConfig {
    var config = VeConfig()
    config.abi_revision = VE_ABI_REVISION
    config.capabilities = VE_CAPABILITY_AUDIO_INPUT | (streaming ? VE_CAPABILITY_STT_STREAMING : 0)
    config.policy.min_take_seconds = 0.3
    config.policy.speech_queue_limit = 16
    config.policy.silence_floor_dbfs = -45
    config.policy.retain_take_audio = 1
    return config
}

private func createHandle(_ value: VeConfig) throws -> UInt64 {
    var config = value
    var handle: UInt64 = 0
    var batch = VeBatch()
    defer { ve_release(&batch) }
    let status = ve_create(&config, &handle, &batch)
    try #require(status == VE_STATUS_OK)
    expectEmpty(batch)
    try #require(handle != 0)
    return handle
}

private func bridgeInput(_ tag: UInt32, operation: UInt64 = 0) -> VeInput {
    var input = VeInput()
    input.tag = tag
    input.operation = operation
    return input
}

private func startInput(transcribe: Bool = false) -> VeInput {
    var input = bridgeInput(VE_INPUT_START_TURN)
    input.origin = VE_ORIGIN_HUMAN
    input.transcribe = transcribe ? 1 : 0
    return input
}

private func withStep<Result>(
    _ handle: UInt64, _ value: VeInput, status expectedStatus: Int32 = VE_STATUS_OK,
    _ inspect: (VeBatch) throws -> Result
) throws -> Result {
    var input = value
    var batch = VeBatch()
    defer { ve_release(&batch) }
    let status = ve_step(handle, &input, &batch)
    try #require(status == expectedStatus)
    return try inspect(batch)
}

private func expectEmptyStep(_ handle: UInt64, _ input: VeInput, status: Int32 = VE_STATUS_OK) throws {
    try withStep(handle, input, status: status, expectEmpty)
}

private func expectEmpty(_ batch: VeBatch) {
    #expect(batch.count == 0)
    #expect(batch.effects == nil)
    #expect(batch.storage == nil)
}

private func bridgeEffects(in batch: VeBatch) throws -> UnsafeBufferPointer<VeEffect> {
    let count = try #require(Int(exactly: batch.count))
    guard count > 0 else { return UnsafeBufferPointer(start: nil, count: 0) }
    return UnsafeBufferPointer(start: try #require(batch.effects), count: count)
}

private func startStreaming(on handle: UInt64) throws -> (capture: UInt64, stt: UInt64) {
    try withStep(handle, startInput(transcribe: true)) { batch in
        let effects = try bridgeEffects(in: batch)
        let capture = try #require(effects.first { $0.tag == VE_EFFECT_START_CAPTURE }?.operation)
        let stt = try #require(effects.first { $0.tag == VE_EFFECT_BEGIN_STREAMING_STT }?.operation)
        return (capture, stt)
    }
}

private func admitPCM(on handle: UInt64, capture: UInt64) throws {
    try pcm.withUnsafeBufferPointer { samples in
        var input = bridgeInput(VE_INPUT_AUDIO, operation: capture)
        input.samples = VeSamples(data: samples.baseAddress, count: UInt64(samples.count))
        try withStep(handle, input) { batch in
            let effects = try bridgeEffects(in: batch)
            let admission = try #require(effects.first { $0.tag == VE_EFFECT_ADMIT_AUDIO }?.admission)
            #expect(admission == (VE_ADMIT_TO_TAKE | VE_ADMIT_TO_STT))
        }
    }
}

private func withFailureInput(bytes: [UInt8], operation: UInt64, _ body: (VeInput) throws -> Void) throws {
    try bytes.withUnsafeBufferPointer { bytes in
        let text = VeText(data: bytes.baseAddress, count: UInt64(bytes.count), present: 1, reserved: 0)
        var failure = VeFailure()
        failure.module = VE_MODULE_STT
        failure.kind = VE_FAILURE_RECOVERABLE
        failure.code = text
        failure.message = text
        try withUnsafePointer(to: failure) { failure in
            var input = bridgeInput(VE_INPUT_STT_FAILED, operation: operation)
            input.failure = failure
            try body(input)
        }
    }
}

private func withTranscriptInput(state: UInt32, operation: UInt64, _ body: (VeInput) throws -> Void) throws {
    var transcript = VeTranscript()
    transcript.text.present = 1
    transcript.state = state
    try withUnsafePointer(to: transcript) { transcript in
        var input = bridgeInput(VE_INPUT_STT_RESULT, operation: operation)
        input.transcript = transcript
        try body(input)
    }
}

private func stopAndExpectFailure(on handle: UInt64, turn: UInt64, code: String) throws {
    try withStep(handle, bridgeInput(VE_INPUT_STOP_TURN)) { batch in
        let emitted = try bridgeEffects(in: batch).compactMap(\.event)
        let tags = emitted.map { $0.pointee.tag }
        try #require(tags == [VE_EVENT_TURN_FAILED, VE_EVENT_SESSION_STATE])
        let failed = emitted[0].pointee
        #expect(failed.turn == turn)
        #expect(emitted[1].pointee.state == VE_STATE_IDLE)
        let failure = try #require(failed.failure?.pointee)
        let bytes = try #require(failure.code.data)
        let count = try #require(Int(exactly: failure.code.count))
        #expect(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self) == code)
    }
}
