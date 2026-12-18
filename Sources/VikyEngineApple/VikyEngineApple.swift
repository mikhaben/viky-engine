// Compatibility umbrella for consumers that want every Apple adapter from one import.
//
// `@_exported` is intentionally isolated to this file. It preserves ordinary rebuilt-source code
// that imports `VikyEngineApple` and uses unqualified adapter names. The concrete declarations now
// belong to the four modules below, so module-qualified names and binary module identity are not
// compatibility promises; new consumers should import only the product they use.
@_exported import VikyEngineAppleAudio
@_exported import VikyEngineAppleMeeting
@_exported import VikyEngineAppleSTT
@_exported import VikyEngineAppleSupport
@_exported import VikyEngineAppleTTS
