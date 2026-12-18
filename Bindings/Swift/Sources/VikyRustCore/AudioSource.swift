import Synchronization
import VikyEngineAppleAudio
import VikyEngineCore

public final class InputPacketSource: Sendable {
    public typealias Packets = AsyncThrowingStream<TimestampedInputPacket, any Error>
    public typealias EndObservation = @Sendable () async -> Void
    public typealias ObserveDevices =
        @Sendable (_ recipient: @escaping AudioDeviceEventRecipient) -> EndObservation

    public struct Route: Sendable {
        public let deviceUID: String
        public let open: @Sendable (_ capacitySamples: Int) async throws(EngineFailure) -> Packets

        public init(
            deviceUID: String,
            open: @escaping @Sendable (_ capacitySamples: Int) async throws(EngineFailure) -> Packets
        ) {
            self.deviceUID = deviceUID
            self.open = open
        }
    }

    let devices: @Sendable () async throws(EngineFailure) -> [AudioDevice]
    let observeDevices: ObserveDevices
    let route: @Sendable (AudioDeviceSelection) throws(EngineFailure) -> Route
    let select: @Sendable (AudioDeviceSelection) async -> Void
    let stop: @Sendable () async -> Void
    let now: @Sendable () -> UInt64
    private let isClaimed = Atomic<Bool>(false)

    public init(
        devices: @escaping @Sendable () async throws(EngineFailure) -> [AudioDevice],
        observeDevices: @escaping ObserveDevices,
        route: @escaping @Sendable (AudioDeviceSelection) throws(EngineFailure) -> Route,
        select: @escaping @Sendable (AudioDeviceSelection) async -> Void,
        stop: @escaping @Sendable () async -> Void,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.devices = devices
        self.observeDevices = observeDevices
        self.route = route
        self.select = select
        self.stop = stop
        self.now = now
    }

    public convenience init(_ input: AppleAudioInput) {
        self.init(
            devices: { () async throws(EngineFailure) in try await input.devices() },
            observeDevices: { recipient in
                let endObservation = input.observeDeviceEvents(recipient)
                return { endObservation() }
            },
            route: { selection throws(EngineFailure) in
                let device = try input.resolveInputDevice(selection)
                return Route(deviceUID: device.uid) { capacitySamples throws(EngineFailure) in
                    try await input.startTimestamped(on: device, capacitySamples: capacitySamples)
                }
            },
            select: { await input.setPreferredDevice($0) },
            stop: { await input.stop() },
            now: { AppleAudioInput.captureClockNanoseconds })
    }

    func claim() throws(EngineFailure) {
        guard isClaimed.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged
        else { throw audioFailure("input-busy", "another capture on this input has not finished closing") }
    }

    func relinquish() {
        isClaimed.store(false, ordering: .releasing)
    }
}
