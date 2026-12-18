import FluidAudio

/// One speaker's exclusive run of speech, as a diarizer's frame-level output reports it.
public struct MeetingSpeakerRun: Sendable, Equatable {
    public let speakerID: String
    public let startSeconds: Double
    public let endSeconds: Double

    public init(speakerID: String, startSeconds: Double, endSeconds: Double) {
        self.speakerID = speakerID
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public struct MeetingSpeakerTurn: Sendable, Equatable {
    public let speakerID: String
    public let startSeconds: Double
    public let endSeconds: Double

    public init(speakerID: String, startSeconds: Double, endSeconds: Double) {
        self.speakerID = speakerID
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public enum MeetingSpeakerTurns {
    /// Same-speaker runs closer than this become one turn — FluidAudio's
    /// `DiarizerConfig.minSilenceGap` default.
    public static let mergeGapSeconds = 0.5
    /// The shortest audio the batch decoder accepts: Parakeet throws `stt-audio-too-short` below
    /// `ASRConstants.minimumAudioDurationSeconds` (FluidAudio `Shared/ASRConstants.swift:15`).
    public static let minimumTurnSeconds = ASRConstants.minimumAudioDurationSeconds

    /// Turns exclusive (non-overlapping) runs into decodable turns: sorted, non-overlapping, each at
    /// least ``minimumTurnSeconds`` and at most `maxTurnSeconds` when that is non-nil.
    ///
    /// Same-speaker runs separated by less than ``mergeGapSeconds`` join. A turn shorter than the
    /// minimum is absorbed into the preceding turn (extending its end), else into the following
    /// turn (extending its start), each only when the gap to it is at most ``mergeGapSeconds``; a
    /// short turn with no neighbour that close is dropped, so a cough an hour after a turn cannot
    /// stretch it across the silence between. A long turn is cut into
    /// `maxTurnSeconds` pieces keeping its speaker, and a tail shorter than the minimum is folded
    /// into the piece before it, so that piece may run up to one minimum over the cap.
    ///
    /// A short turn that starts or ends exactly at one of `seamEdges` is kept as it is: it is one
    /// piece of a run the live grid cut, and seam repair rejoins it with the piece on the other side
    /// of the edge. The caller decodes it padded to the minimum.
    public static func turns(
        from runs: [MeetingSpeakerRun], maxTurnSeconds: Double?, seamEdges: [Double] = []
    ) -> [MeetingSpeakerTurn] {
        let sorted =
            runs
            .filter { $0.endSeconds > $0.startSeconds }
            .sorted {
                if $0.startSeconds != $1.startSeconds { return $0.startSeconds < $1.startSeconds }
                return $0.endSeconds < $1.endSeconds
            }
            .map {
                MeetingSpeakerTurn(speakerID: $0.speakerID, startSeconds: $0.startSeconds, endSeconds: $0.endSeconds)
            }

        let candidates = joinSameSpeaker(sorted)
        var absorbed: [MeetingSpeakerTurn] = []
        var pendingStart: Double?
        for (index, candidate) in candidates.enumerated() {
            var turn = candidate
            if let start = pendingStart {
                turn = MeetingSpeakerTurn(speakerID: turn.speakerID, startSeconds: start, endSeconds: turn.endSeconds)
                pendingStart = nil
            }
            let seamPiece = seamEdges.contains(turn.startSeconds) || seamEdges.contains(turn.endSeconds)
            guard turn.endSeconds - turn.startSeconds < minimumTurnSeconds, !seamPiece else {
                absorbed.append(turn)
                continue
            }
            if let previous = absorbed.last, turn.startSeconds - previous.endSeconds <= mergeGapSeconds {
                absorbed[absorbed.count - 1] = MeetingSpeakerTurn(
                    speakerID: previous.speakerID, startSeconds: previous.startSeconds, endSeconds: turn.endSeconds)
            } else if index + 1 < candidates.count,
                candidates[index + 1].startSeconds - turn.endSeconds <= mergeGapSeconds
            {
                pendingStart = turn.startSeconds
            }
        }

        let joined = joinSameSpeaker(absorbed)
        guard let maxTurnSeconds, maxTurnSeconds > 0 else { return joined }
        return joined.flatMap { cut($0, maxTurnSeconds: maxTurnSeconds) }
    }

    private static func joinSameSpeaker(_ turns: [MeetingSpeakerTurn]) -> [MeetingSpeakerTurn] {
        var joined: [MeetingSpeakerTurn] = []
        for turn in turns {
            if let last = joined.last, last.speakerID == turn.speakerID,
                turn.startSeconds - last.endSeconds < mergeGapSeconds
            {
                joined[joined.count - 1] = MeetingSpeakerTurn(
                    speakerID: last.speakerID, startSeconds: last.startSeconds,
                    endSeconds: max(last.endSeconds, turn.endSeconds))
            } else {
                joined.append(turn)
            }
        }
        return joined
    }

    private static func cut(_ turn: MeetingSpeakerTurn, maxTurnSeconds: Double) -> [MeetingSpeakerTurn] {
        var pieces: [MeetingSpeakerTurn] = []
        var start = turn.startSeconds
        while start < turn.endSeconds {
            var end = min(turn.endSeconds, start + maxTurnSeconds)
            if turn.endSeconds - end < minimumTurnSeconds { end = turn.endSeconds }
            pieces.append(MeetingSpeakerTurn(speakerID: turn.speakerID, startSeconds: start, endSeconds: end))
            start = end
        }
        return pieces
    }
}
