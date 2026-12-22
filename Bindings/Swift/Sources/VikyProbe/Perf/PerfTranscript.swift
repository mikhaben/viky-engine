import Foundation
import VikyEngineCore
import VikyRust

@Sendable func runPerfTranscript() async throws {
    for segments in [60, 240, 960] {
        let raw = try makeSegments(segments)
        let row = PerfRow("meeting", "transcript-growth-\(segments)", per: "segment", units: Double(segments))
        try await row.measure(runs: 3) {
            let transcript = try RustMeetingTranscript()
            for segment in raw { try transcript.add(raw: segment) }
        }
    }
}

private func makeSegments(_ count: Int) throws -> [MeetingTranscriptSegment] {
    let text = Array(repeating: "meeting", count: 75).joined(separator: " ")
    return try (0..<count).map { index in
        let start = Double(index / 2) * 30
        guard
            let segment = MeetingTranscriptSegment(
                source: index.isMultiple(of: 2) ? .system : .microphone, startSeconds: start, endSeconds: start + 29,
                text: text)
        else { throw ProbeFailure(description: "cannot form meeting segment \(index)") }
        return segment
    }
}
