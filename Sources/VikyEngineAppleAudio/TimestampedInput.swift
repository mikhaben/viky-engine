import AudioToolbox
import CoreAudio
import CoreMedia
import Foundation
import VikyEngineCore

public struct ResolvedInputDevice: Sendable, Equatable {
    public enum Match: Sendable, Equatable {
        case exact
        case sameModel
        case systemDefault
    }

    public let uid: String
    public let selection: AudioDeviceSelection
    public let match: Match

    var replacesMissingPin: Bool { selection != .systemDefault && match == .systemDefault }
}

public struct TimestampedInputPacket: Sendable, Equatable {
    public let samples: [Float]
    public let startSample: Int64
    public let captureNanoseconds: UInt64?
    public let graphEpoch: UInt64
    public let deviceUID: String

    public init(
        samples: [Float], startSample: Int64, captureNanoseconds: UInt64?, graphEpoch: UInt64, deviceUID: String
    ) {
        self.samples = samples
        self.startSample = startSample
        self.captureNanoseconds = captureNanoseconds
        self.graphEpoch = graphEpoch
        self.deviceUID = deviceUID
    }
}

extension AppleAudioInput {
    public convenience init(prefersDirectBluetooth: @escaping @Sendable (String) -> Bool) {
        self.init(
            permission: { try await MicPermission.ensure() },
            findDirectInput: DirectInputTarget.finder(prefersDirectBluetooth: prefersDirectBluetooth))
    }

    public static var captureClockNanoseconds: UInt64 {
        AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
    }

    public func resolveInputDevice(
        _ selection: AudioDeviceSelection
    ) throws(EngineFailure) -> ResolvedInputDevice {
        guard let device = try AudioDeviceCatalog.resolvedInput(for: selection) else {
            throw TimestampedInputFailure.noInputDevice
        }
        return device
    }

    public func startTimestamped(
        on device: ResolvedInputDevice, capacitySamples: Int
    ) async throws(EngineFailure) -> AsyncThrowingStream<TimestampedInputPacket, any Error> {
        let requestedAt = CMClockGetTime(CMClockGetHostTimeClock())
        guard capacitySamples > 0 else {
            throw TimestampedInputFailure.invalidCapacity(capacitySamples)
        }
        let route = TimestampedInputRoute(device: device, capacitySamples: capacitySamples, requestedAt: requestedAt) {
            [weak self] epoch in
            guard let self else { return }
            Task { await self.rebuildTimestampedGraph(epoch) }
        }
        _ = try await start(bufferingPolicy: .bufferingOldest(1), timestamped: route)
        let reader = TimestampedInputReader(route: route)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }
}

private final class TimestampedInputReader: Sendable {
    private let route: TimestampedInputRoute

    init(route: TimestampedInputRoute) {
        self.route = route
    }

    deinit { route.cancel() }

    func next() async throws -> TimestampedInputPacket? { try await route.next() }
}

enum TimestampedInputFailure {
    static let noInputDevice = failure("no-input-device", "no usable input device")
    static let superseded = failure(
        "timestamped-input-superseded", "another capture started on this input before this one stopped")
    static let cancelled = failure("timestamped-input-cancelled", "the capture reader was cancelled")
    static let unidentifiedDevice = failure(
        "input-device-unidentified", "the capture device reports no UID, so its audio cannot be attributed")

    static func deviceLost(_ uid: String) -> EngineFailure {
        failure("input-device-lost", "capture device \(uid) is no longer the bound input")
    }

    static func deviceChanged(expected: String, bound: String) -> EngineFailure {
        failure("input-device-changed", "capture was authorized for device \(expected), but the graph bound \(bound)")
    }

    static func invalidCapacity(_ samples: Int) -> EngineFailure {
        failure("timestamped-input-capacity", "capacity_samples=\(samples), allowed >= 1")
    }

    static func overflow(capacity: Int, buffered: Int, asked: Int) -> EngineFailure {
        failure(
            "timestamped-input-overflow",
            "max_buffered_samples=\(capacity), buffered_samples=\(buffered), asked_samples=\(asked)")
    }

    private static func failure(_ code: String, _ message: String) -> EngineFailure {
        EngineFailure(module: .audioInput, kind: .recoverable, code: code, message: message)
    }
}
