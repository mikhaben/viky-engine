import Foundation
import VikyEngineAppleAudio
import VikyEngineAppleMeeting
import VikyEngineAppleSTT
import VikyEngineCore

let request = MeetingStartRequest(systemAudioURL: URL(fileURLWithPath: "/tmp/system.caf"))
_ = request
_ = AppleAudioInput.self
_ = ParakeetSTTEngine.self
_ = MeetingSession.self
