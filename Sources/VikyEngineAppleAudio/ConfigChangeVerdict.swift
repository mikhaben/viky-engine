import AVFoundation

/// The action for one AVAudioEngine configuration-change notification.
package enum ConfigChangeVerdict: Equatable {
    case ignore
    case restart
    case endStream

    /// Compares the current graph format with the format a tap was built for.
    ///
    /// `captureActive` is whether the graph still has a live consumer. A notification that was
    /// already queued when its observer was removed still runs, and with no consumer it must not
    /// bring a stopped graph back up.
    package static func evaluate(
        tapFormat: AVAudioFormat?, currentFormat: AVAudioFormat, engineIsRunning: Bool,
        captureActive: Bool
    ) -> Self {
        guard captureActive else { return .ignore }
        guard let tapFormat, tapFormat == currentFormat else { return .endStream }
        return engineIsRunning ? .ignore : .restart
    }
}
