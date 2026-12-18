import VikyEngineAppleMeeting
import VikyEngineCore
import VikyRustAppleMeeting
import VikyRustCore

let assemble: (MeetingModules) -> RustMeetingModules = RustMeetingModules.init(apple:)
print("meeting=\(type(of: assemble))")
