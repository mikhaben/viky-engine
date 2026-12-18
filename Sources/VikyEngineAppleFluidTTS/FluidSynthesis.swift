import Foundation
import VikyEngineAppleTTSSupport

extension NativeSynthesis {
    public static func pocketTTS(
        directory: URL, voice: String = PocketTTSEngine.defaultVoice, clonedVoiceFile: URL? = nil,
        cache: PocketTTSModelCache = .shared
    ) -> NativeSynthesis {
        NativeSynthesis(
            engine: PocketTTSEngine(
                directory: directory, voice: voice, clonedVoiceFile: clonedVoiceFile, cache: cache))
    }

    public static func kokoro(
        modelsDirectory: URL, voice: String = KokoroTTSEngine.defaultVoice, cache: KokoroModelCache = .shared
    ) -> NativeSynthesis {
        NativeSynthesis(engine: KokoroTTSEngine(modelsDirectory: modelsDirectory, voice: voice, cache: cache))
    }

    public static func supertonic3(
        modelsDirectory: URL, voice: String = Supertonic3TTSEngine.defaultVoice, language: String,
        cache: Supertonic3ModelCache = .shared
    ) -> NativeSynthesis {
        NativeSynthesis(
            engine: Supertonic3TTSEngine(
                modelsDirectory: modelsDirectory, voice: voice, language: language, cache: cache))
    }
}
