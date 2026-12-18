import VikyEngineCore

public struct MeetingModules: Sendable {
    public let system: any SystemAudioInput
    public let microphone: (any MeetingMicrophoneInput)?
    public let systemSTT: MeetingSTTLane
    public let microphoneSTT: MeetingSTTLane?
    /// Nil records raw "You/Others" text only.
    public let labelling: MeetingLabellingModules?

    public init(
        system: any SystemAudioInput, microphone: (any MeetingMicrophoneInput)? = nil, systemSTT: MeetingSTTLane,
        microphoneSTT: MeetingSTTLane? = nil, labelling: MeetingLabellingModules? = nil
    ) {
        self.system = system
        self.microphone = microphone
        self.systemSTT = systemSTT
        self.microphoneSTT = microphoneSTT
        self.labelling = labelling
    }
}
