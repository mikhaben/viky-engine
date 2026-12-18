import Foundation

/// Acoustic echo cancellation. **Marker only in v1.**
///
/// The real signatures land with the AEC spec, after the in-`.app` voice-processing measurements —
/// a guessed method set nobody implements would be dead surface the moment it shipped. The marker
/// exists so ``EngineModules`` can carry the slot and ``ModuleKind/aec`` can name failures now.
public protocol AECProcessing: Sendable {}
