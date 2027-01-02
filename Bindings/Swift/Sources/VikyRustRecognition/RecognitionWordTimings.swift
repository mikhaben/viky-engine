import Foundation
import VikyEngineCore

extension RustCloudSTTEngine {
    public struct WordTimings: Sendable {
        let readsWords: Bool
        let fields: [RecognitionField]

        public static let off = Self(readsWords: false, fields: [])
        public static let ifReturned = Self(readsWords: true, fields: [])

        public static func requested(with fields: KeyValuePairs<String, String>) -> Self {
            Self(readsWords: true, fields: fields.map { RecognitionField(name: $0.key, value: $0.value) })
        }

        func words(in answer: Data) -> [WordTiming]? {
            guard readsWords, let words = (try? JSONDecoder().decode(Answer.self, from: answer))?.words else {
                return nil
            }
            let timed = words.compactMap(\.timing)
            return timed.isEmpty ? nil : timed
        }

        private struct Answer: Decodable {
            let words: [Word]?
        }

        private struct Word: Decodable {
            let word: String?
            let text: String?
            let start: Double?
            let end: Double?

            var timing: WordTiming? {
                guard let text = word ?? text, let start, start.isFinite, start >= 0 else { return nil }
                return WordTiming(word: text, start: start, end: max(start, end ?? start))
            }
        }
    }
}
