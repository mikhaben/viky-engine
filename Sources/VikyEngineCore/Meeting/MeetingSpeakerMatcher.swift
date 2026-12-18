import Foundation

/// Matches a voice embedding against stored speaker profiles by cosine distance.
public enum MeetingSpeakerMatcher {
    /// Parrot's measured 0.65 same-voice similarity floor as a distance: 1 − 0.65 (08-26 plan).
    public static let maximumCosineDistance: Float = 0.35

    /// The nearest stored profile within ``maximumCosineDistance``, skipping ids in `claimed`,
    /// name-only profiles (empty embedding), and profiles whose dimension differs.
    public static func bestMatch(
        for embedding: [Float], among profiles: [MeetingSpeakerProfile], excluding claimed: Set<String>
    ) -> MeetingSpeakerProfile? {
        guard !embedding.isEmpty else { return nil }
        var best: (profile: MeetingSpeakerProfile, distance: Float)?
        for profile in profiles
        where !claimed.contains(profile.id) && profile.embedding.count == embedding.count {
            guard let distance = cosineDistance(embedding, profile.embedding),
                distance <= maximumCosineDistance
            else { continue }
            if best.map({ distance < $0.distance }) ?? true { best = (profile, distance) }
        }
        return best?.profile
    }

    /// 1 − cos θ, divided by both norms as FluidAudio's `SpeakerUtilities.cosineDistance` does:
    /// WeSpeaker's raw output is not unit length (the probe measured dot products of 3 and 16),
    /// and profiles stored before embeddings were normalized hold raw means. Nil for a zero vector.
    public static func cosineDistance(_ left: [Float], _ right: [Float]) -> Float? {
        guard left.count == right.count else { return nil }
        var dot: Float = 0
        var leftSquares: Float = 0
        var rightSquares: Float = 0
        for index in left.indices {
            dot += left[index] * right[index]
            leftSquares += left[index] * left[index]
            rightSquares += right[index] * right[index]
        }
        guard leftSquares > 0, rightSquares > 0 else { return nil }
        return 1 - dot / (leftSquares.squareRoot() * rightSquares.squareRoot())
    }

    /// `vector` scaled to unit length; a zero vector is returned unchanged.
    public static func normalized(_ vector: [Float]) -> [Float] {
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0 else { return vector }
        return vector.map { $0 / norm }
    }
}
