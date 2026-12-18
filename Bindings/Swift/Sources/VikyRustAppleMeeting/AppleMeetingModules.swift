import Foundation
import VikyEngineAppleMeeting
import VikyEngineCore
import VikyRustCore

extension RustMeetingModules {
    public init(apple modules: MeetingModules) {
        self.init(
            systemCapture: AppleSystemCapture(input: modules.system),
            microphone: modules.microphone,
            systemSTT: RustMeetingSTTLane(modules.systemSTT),
            microphoneSTT: modules.microphoneSTT.map { RustMeetingSTTLane($0) },
            archives: AppleMeetingArchives(),
            labelling: modules.labelling.map { AppleMeetingLabelling(modules: $0) })
    }
}

extension RustMeetingSTTLane {
    fileprivate init(_ lane: MeetingSTTLane) {
        self.init(engine: lane.engine, windowSeconds: lane.windowSeconds)
    }
}

private struct AppleSystemCapture: RustMeetingSystemCapture {
    let input: any SystemAudioInput

    func start() async throws -> RustMeetingCapture {
        let events = try await input.start()
        return RustMeetingCapture(
            events.map { event -> RustMeetingCaptureEvent in
                switch event {
                case .backend(let backend): .backend(backend)
                case .packet(let packet): .packet(packet)
                }
            })
    }

    func stop() async {
        await input.stop()
    }
}
