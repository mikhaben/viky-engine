import Foundation

public enum MeetingEchoDedup {
    private static let windowSlackSeconds = 2.0
    private static let maximumLengthGap = 0.30
    private static let minimumSimilarity = 0.80
    private static let minimumContainedLength = 10
    private static let substantialLength = 8
    private static let systemicStrongCount = 4
    private static let systemicStrongShare = 0.15
    private static let overwhelmingStrongCount = 20
    private static let confirmedRunLength = 3

    private struct RemoteLine {
        let start: Double
        let end: Double
        let text: [Character]
    }

    public static func apply(_ segments: [MeetingTranscriptSegment]) -> [MeetingTranscriptSegment] {
        guard !segments.isEmpty else { return segments }
        let remote = segments.filter { $0.source == .system }.map {
            RemoteLine(start: $0.startSeconds, end: $0.endSeconds, text: normalized($0.text))
        }
        var echoed = [Bool](repeating: false, count: segments.count)
        var lengths = [Int](repeating: 0, count: segments.count)
        var spokenCount = 0
        var strongCount = 0
        for (index, segment) in segments.enumerated() where segment.source == .microphone {
            let text = normalized(segment.text)
            guard !text.isEmpty else { continue }
            spokenCount += 1
            lengths[index] = text.count
            let earliest = segment.startSeconds - windowSlackSeconds
            let latest = segment.endSeconds + windowSlackSeconds
            echoed[index] = remote.contains { line in
                line.end >= earliest && line.start <= latest && isEcho(text, line.text)
            }
            if echoed[index] && text.count >= substantialLength {
                strongCount += 1
            }
        }
        let strongShare = spokenCount == 0 ? 0 : Double(strongCount) / Double(spokenCount)
        let systemic =
            (strongCount >= systemicStrongCount && strongShare >= systemicStrongShare)
            || strongCount >= overwhelmingStrongCount
        let dropped = systemic ? echoed : confirmedRunMembers(segments, echoed: echoed, lengths: lengths)
        return segments.indices.filter { !dropped[$0] }.map { segments[$0] }
    }

    private static func confirmedRunMembers(
        _ segments: [MeetingTranscriptSegment], echoed: [Bool], lengths: [Int]
    ) -> [Bool] {
        var dropped = [Bool](repeating: false, count: segments.count)
        var index = 0
        while index < segments.count {
            guard echoed[index] else {
                index += 1
                continue
            }
            var members = [index]
            var cursor = index + 1
            while cursor < segments.count {
                if segments[cursor].source == .microphone {
                    if echoed[cursor] {
                        members.append(cursor)
                    } else if lengths[cursor] >= substantialLength {
                        break
                    }
                }
                cursor += 1
            }
            if members.count >= confirmedRunLength {
                for member in members { dropped[member] = true }
            }
            index = cursor
        }
        return dropped
    }

    private static func normalized(_ text: String) -> [Character] {
        var result: [Character] = []
        var pendingSpace = false
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                if pendingSpace { result.append(" ") }
                pendingSpace = false
                result.append(character)
            } else if character.isWhitespace {
                pendingSpace = !result.isEmpty
            }
        }
        return result
    }

    private static func isEcho(_ first: [Character], _ second: [Character]) -> Bool {
        guard !first.isEmpty, !second.isEmpty else { return false }
        let longest = max(first.count, second.count)
        let lengthGap = Double(abs(first.count - second.count)) / Double(longest)
        if lengthGap <= maximumLengthGap {
            let similarity = 1 - Double(editDistance(first, second)) / Double(longest)
            if similarity >= minimumSimilarity { return true }
        }
        let (shorter, longer) = first.count <= second.count ? (first, second) : (second, first)
        return shorter.count >= minimumContainedLength && longer.contains(shorter)
    }

    private static func editDistance(_ first: [Character], _ second: [Character]) -> Int {
        guard !first.isEmpty else { return second.count }
        guard !second.isEmpty else { return first.count }
        var previous = Array(0...second.count)
        var current = [Int](repeating: 0, count: second.count + 1)
        for (row, left) in first.enumerated() {
            current[0] = row + 1
            for (column, right) in second.enumerated() {
                let substitution = previous[column] + (left == right ? 0 : 1)
                current[column + 1] = min(substitution, previous[column + 1] + 1, current[column] + 1)
            }
            swap(&previous, &current)
        }
        return previous[second.count]
    }
}
