struct StreamedTranscript {
    private let terms: [String]
    private var locked = ""
    private var uncorrected = ""

    private static let separatorsNoTermSpans: Set<Character> = [
        ".", "!", "?", "…", ",", ";", ":", "。", "！", "？", "，", "；", "：", "、",
    ]

    init(terms: [String]) {
        self.terms = terms
    }

    func preview(endingWith tail: String) -> String {
        Self.join(locked, Self.join(uncorrected, tail))
    }

    func final(endingWith tail: String) -> String {
        Self.join(locked, corrected(Self.join(uncorrected, tail)))
    }

    mutating func lock(adding text: String) -> String? {
        uncorrected = Self.join(uncorrected, text)
        let lockable = lockablePrefix(of: uncorrected)
        guard lockable.isEmpty == false else { return nil }
        locked = Self.join(locked, corrected(String(lockable)))
        uncorrected = String(uncorrected[lockable.endIndex...].drop(while: \.isWhitespace))
        return locked
    }

    private func lockablePrefix(of text: String) -> Substring {
        guard terms.isEmpty == false else { return text[...] }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard let boundary = words.last(where: Self.endsInSeparator) else { return "" }
        return text[..<boundary.endIndex]
    }

    private static func endsInSeparator(_ word: Substring) -> Bool {
        guard let last = word.last else { return false }
        return separatorsNoTermSpans.contains(last)
    }

    private func corrected(_ text: String) -> String {
        ParakeetSTTEngine.applyVocabularyCorrection(text, terms: terms)
    }

    private static func join(_ left: String, _ right: String) -> String {
        guard left.isEmpty == false else { return right }
        guard right.isEmpty == false else { return left }
        return "\(left) \(right)"
    }
}
