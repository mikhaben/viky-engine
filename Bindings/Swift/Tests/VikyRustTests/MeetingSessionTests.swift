import Testing
import VikyEngineCore
import VikyRust

@Suite("Rust meeting session", .timeLimit(.minutes(1)))
struct MeetingSessionTests {
    @Test("a live meeting archives both lanes on one timeline and transcribes each window")
    func liveMeetingKeepsBothLanes() async throws {
        let fixture = MeetingFixture(streaming: true)
        let session = try fixture.makeSession()
        let events = await session.events()
        try await session.start(MeetingFixture.start)
        let result = await session.stop()

        #expect(result.state == .completed)
        #expect(result.durationSeconds == 31)
        #expect(result.sourceFailures.isEmpty)
        #expect(result.laneOutcomes == [.system: .captured, .microphone: .captured])
        #expect(
            result.segments.map { SegmentSummary($0) } == [
                SegmentSummary(.microphone, 0, 0.5, "mic fixture 0"),
                SegmentSummary(.system, 0, 16_001.0 / 16_000, "system fixture 0"),
                SegmentSummary(.microphone, 30, 30.5, "mic fixture 1"),
                SegmentSummary(.system, 30, 31, "system fixture 1"),
            ])
        #expect(fixture.archives.sampleCount(at: systemArchive) == 496_000)
        #expect(fixture.archives.sampleCount(at: microphoneArchive) == 488_000)

        let seen = await eventsUntilFinished(events)
        #expect(states(in: seen) == [.preparing, .recording, .stopping, .transcribing, .completed])
        #expect(seen.last == .finished(result))
        let published = seen.compactMap { if case .transcriptSegment(let segment) = $0 { segment } else { nil } }
        #expect(Set(published.map(\.id)) == Set(result.segments.map(\.id)))
    }

    @Test("an after-Stop meeting decodes what it recorded once capture ends")
    func deferredMeetingDecodesItsOwnArchive() async throws {
        let fixture = MeetingFixture(streaming: false)
        let session = try fixture.makeSession()
        try await session.start(MeetingFixture.start)
        #expect(fixture.systemSTT.samplesPerWindow.isEmpty)
        let result = await session.stop()
        #expect(result.state == .completed)
        #expect(result.segments.map { SegmentSummary($0) } == savedProjection)
        #expect(fixture.systemSTT.samplesPerWindow == [0: 480_000, 1: 16_000])
    }

    @Test("saved audio replays window by window in both transcription modes", arguments: [true, false])
    func replayCoversBothArchives(streaming: Bool) async throws {
        let fixture = MeetingFixture(streaming: streaming, archives: .recorded())
        let result = try await fixture.makeSession().replay(try bothArchives())
        #expect(result.state == .completed)
        #expect(result.durationSeconds == 31)
        #expect(result.segments.map { SegmentSummary($0) } == savedProjection)
        #expect(result.laneOutcomes.isEmpty)
        #expect(fixture.systemSTT.samplesPerWindow == [0: 480_000, 1: 16_000])
        #expect(fixture.microphoneSTT.samplesPerWindow == [0: 480_000, 1: 8_000])
    }

    @Test("a truncated archive costs its last window and nothing from the other lane")
    func shortReadKeepsTheRest() async throws {
        let fixture = MeetingFixture(
            streaming: false, archives: .recorded(readableSamples: [systemArchive: 480_000]))
        let result = try await fixture.makeSession().replay(try bothArchives())
        #expect(result.state == .partial)
        #expect(result.sourceFailures.mapValues(\.code) == [.system: "meeting-deferred-short-read"])
        #expect(result.segments.map { SegmentSummary($0) } == Array(savedProjection.prefix(3)))
    }

    @Test("a failing recognizer stops its own lane only")
    func recognizerFailureIsPerLane() async throws {
        let fixture = MeetingFixture(streaming: true, microphoneSpeech: .fails(meetingFailure("model-crashed")))
        let session = try fixture.makeSession()
        try await session.start(MeetingFixture.start)
        let result = await session.stop()
        #expect(result.state == .partial)
        #expect(result.sourceFailures.mapValues(\.code) == [.microphone: "model-crashed"])
        #expect(result.segments.map(\.source) == [.system, .system])
        #expect(fixture.archives.sampleCount(at: microphoneArchive) == 488_000)
    }

    @Test("a microphone that cannot open leaves system audio recording")
    func microphoneStartFailureIsPartial() async throws {
        let fixture = MeetingFixture(
            streaming: true, microphone: ScriptedCapture([], startFailure: meetingFailure("microphone-busy")))
        let session = try fixture.makeSession()
        try await session.start(MeetingFixture.start)
        let result = await session.stop()
        #expect(result.state == .partial)
        #expect(result.sourceFailures.mapValues(\.code) == [.microphone: "microphone-busy"])
        #expect(result.segments.map(\.source) == [.system, .system])
    }

    @Test("concurrent stops share one result and a later stop returns it again")
    func stopsShareOneResult() async throws {
        let session = try MeetingFixture(streaming: true).makeSession()
        try await session.start(MeetingFixture.start)
        async let first = session.stop()
        async let second = session.stop()
        let results = await (first, second)
        #expect(results.0 == results.1)
        #expect(await session.stop() == results.0)
        #expect(await session.cancel() == results.0)
    }

    @Test("a second start is refused without touching the running meeting")
    func secondStartIsRefused() async throws {
        let session = try MeetingFixture(streaming: true).makeSession()
        try await session.start(MeetingFixture.start)
        await #expect {
            try await session.start(MeetingFixture.start)
        } throws: {
            hasCode($0, "meeting-already-active")
        }
        #expect(await session.stop().state == .completed)
    }

    @Test("cancelling a pending start fails it and closes the capture that opens late")
    func lateCaptureIsClosed() async throws {
        let system = ScriptedCapture(systemPackets, isHeld: true)
        let session = try MeetingFixture(streaming: true, system: system).makeSession()
        let start = Task { try await session.start(MeetingFixture.start) }
        await system.waitForStarts(1)
        start.cancel()
        await #expect { try await start.value } throws: { hasCode($0, "meeting-start-cancelled") }
        await system.release()
        #expect(await session.cancel().state == .cancelled)
        #expect(await system.isOpen == false)
    }

    @Test("cancelling a replay caller aborts the decoder and returns no partial text")
    func cancelledReplayStopsDecoding() async throws {
        let fixture = MeetingFixture(streaming: false, systemSpeech: .hangs, archives: .recorded())
        let session = try fixture.makeSession()
        let request = try bothArchives()
        let replay = Task { try await session.replay(request) }
        var began = fixture.systemSTT.began.makeAsyncIterator()
        await began.next()
        replay.cancel()
        let result = try await replay.value
        #expect(result.state == .cancelled)
        #expect(result.segments.isEmpty)
        var abandoned = fixture.systemSTT.abandoned.makeAsyncIterator()
        await abandoned.next()
    }

    @Test("stopping the archive keeps a live meeting transcribing")
    func archivingCanStopAlone() async throws {
        let fixture = MeetingFixture(streaming: true)
        let session = try fixture.makeSession()
        let events = await session.events()
        try await session.start(MeetingFixture.start)
        for await event in events {
            if case .sourceLevel(.system, _) = event { break }
        }
        await session.stopArchiving()
        #expect(fixture.archives.sampleCount(at: systemArchive) != nil)
        let result = await session.stop()
        #expect(result.state == .completed)
        #expect(result.segments.count == 4)
    }

    @Test("labelled windows reach the result with a speaker on every turn")
    func labelsReachTheResult() async throws {
        let fixture = MeetingFixture(
            streaming: true,
            system: ScriptedCapture([meetingPacket(at: 10, count: 16_000, value: 0.5)]),
            microphone: ScriptedCapture([meetingPacket(at: 10, count: 8_000, value: 0.25)]),
            labelling: ScriptedLabelling(failure: nil))
        let session = try fixture.makeSession()
        try await session.start(MeetingFixture.start)
        let result = await session.stop()
        #expect(result.labellingComplete == [.system: true, .microphone: true])
        let labelled = result.labelledWindows.flatMap(\.segments)
        #expect(
            labelled.map { SegmentSummary($0) } == [
                SegmentSummary(.microphone, 0, 0.5, "labelled turn"),
                SegmentSummary(.system, 0, 1, "labelled turn"),
            ])
        #expect(labelled.first?.speakerID == MeetingSpeakerProfile.selfID)
        #expect(labelled.last?.speakerID != nil)
        #expect(try result.mergingLabelledWindows().segments == labelled)
    }

    @Test("a labelling model that cannot load leaves the raw transcript intact")
    func labellingLoadFailureIsNotFatal() async throws {
        let fixture = MeetingFixture(
            streaming: true, labelling: ScriptedLabelling(failure: meetingFailure("meeting-diarizer-missing")))
        let session = try fixture.makeSession()
        let events = await session.events()
        try await session.start(MeetingFixture.start)
        let result = await session.stop()
        #expect(result.state == .completed)
        #expect(result.segments.count == 4)
        #expect(result.labellingComplete == [.system: false, .microphone: false])
        let stopped = await eventsUntilFinished(events).compactMap { event -> String? in
            if case .labellingStopped(_, let failure) = event { failure.code } else { nil }
        }
        #expect(stopped == ["meeting-diarizer-missing", "meeting-diarizer-missing"])
    }

    @Test("releasing a recording session closes both captures")
    func releaseClosesCaptures() async throws {
        let fixture = MeetingFixture(streaming: true)
        var session: RustMeetingSession? = try fixture.makeSession()
        let events = try #require(await session?.events())
        try await session?.start(MeetingFixture.start)
        session = nil
        await fixture.system.waitForStops(1)
        await fixture.microphone.waitForStops(1)
        for await event in events { #expect(event != .stateChanged(.completed)) }
    }

    @Test("an unusable recognition window is refused by name")
    func invalidWindowIsRefused() {
        let fixture = MeetingFixture(streaming: true)
        let modules = RustMeetingModules(
            systemCapture: fixture.system,
            systemSTT: RustMeetingSTTLane(engine: fixture.systemSTT, windowSeconds: 0),
            archives: fixture.archives)
        #expect { try RustMeetingSession(modules: modules) } throws: { hasCode($0, "meeting-invalid-configuration") }
    }
}

private let savedProjection = [
    SegmentSummary(.microphone, 0, 30, "mic fixture 0"),
    SegmentSummary(.system, 0, 30, "system fixture 0"),
    SegmentSummary(.microphone, 30, 30.5, "mic fixture 1"),
    SegmentSummary(.system, 30, 31, "system fixture 1"),
]

private func bothArchives() throws -> MeetingReplayRequest {
    try #require(MeetingReplayRequest(systemAudioURL: systemArchive, microphoneAudioURL: microphoneArchive))
}

private func hasCode(_ error: any Error, _ code: String) -> Bool {
    (error as? EngineFailure)?.code == code
}

private func eventsUntilFinished(_ events: AsyncStream<MeetingEvent>) async -> [MeetingEvent] {
    var seen: [MeetingEvent] = []
    for await event in events {
        seen.append(event)
        if case .finished = event { break }
    }
    return seen
}

private func states(in events: [MeetingEvent]) -> [MeetingState] {
    events.compactMap { if case .stateChanged(let state) = $0 { state } else { nil } }
}
