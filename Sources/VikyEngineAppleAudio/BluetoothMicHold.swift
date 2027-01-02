import Dispatch
import os

protocol BluetoothMicHoldHardware: Sendable {
    func open(deviceUID: String, requiresSystemDefault: Bool, mayStart: @Sendable () -> Bool)
        -> (any BluetoothMicHoldConnection)?
}

protocol BluetoothMicHoldConnection {
    func canContinue() -> Bool
    func close()
}

@MainActor
public final class BluetoothMicHold {
    private let worker: BluetoothMicHoldWorker
    private let now: @Sendable () -> DispatchTime
    private var request: BluetoothMicHoldRequest?
    private var lastPublishedHolding = false

    public var isHolding: Bool { worker.isHolding }
    public var onChange: (@MainActor (Bool) -> Void)?

    public nonisolated func holds(_ deviceUID: String) -> Bool {
        worker.holds(deviceUID)
    }

    public nonisolated convenience init() {
        self.init(
            hardware: BluetoothMicHoldHAL(),
            queue: DispatchQueue(label: "viky.bluetooth-mic-hold", qos: .userInitiated)
        )
    }

    nonisolated init(
        hardware: any BluetoothMicHoldHardware,
        queue: DispatchQueue,
        now: @escaping @Sendable () -> DispatchTime = { .now() }
    ) {
        worker = BluetoothMicHoldWorker(hardware: hardware, queue: queue, now: now)
        self.now = now
    }

    deinit {
        request?.cancel()
        worker.cancel()
    }

    public func arm(deviceUID: String, requiresSystemDefault: Bool = true) {
        guard !deviceUID.isEmpty else { return }
        if let request {
            if request.deviceUID == deviceUID, request.requiresSystemDefault == requiresSystemDefault {
                guard !request.isLive else { return }
            } else {
                request.cancel()
            }
        }
        let next = BluetoothMicHoldRequest(deviceUID: deviceUID, requiresSystemDefault: requiresSystemDefault)
        request = next
        worker.arm(next) { [weak self] in
            guard let self else { return }
            let holding = isHolding
            guard holding != lastPublishedHolding else { return }
            lastPublishedHolding = holding
            onChange?(holding)
        }
    }

    public func beginIdle() {
        guard let request, request.beginIdle(until: now() + .seconds(20)) else { return }
        worker.refresh()
    }

    public func cancel() {
        request?.cancel()
        request = nil
        worker.cancel()
    }
}

private final class BluetoothMicHoldRequest: Sendable {
    private enum Phase {
        case live
        case idle(until: DispatchTime)
        case canceled
    }

    let deviceUID: String
    let requiresSystemDefault: Bool
    private let phase = OSAllocatedUnfairLock(initialState: Phase.live)

    init(deviceUID: String, requiresSystemDefault: Bool) {
        self.deviceUID = deviceUID
        self.requiresSystemDefault = requiresSystemDefault
    }

    var isLive: Bool {
        phase.withLock {
            if case .live = $0 { return true }
            return false
        }
    }

    func beginIdle(until: DispatchTime) -> Bool {
        phase.withLock {
            guard case .live = $0 else { return false }
            $0 = .idle(until: until)
            return true
        }
    }

    func cancel() {
        phase.withLock { $0 = .canceled }
    }

    func nextCheck(at time: DispatchTime) -> DispatchTime? {
        let nextPoll = time + .milliseconds(500)
        return phase.withLock {
            switch $0 {
            case .live: return nextPoll
            case .idle(let deadline): return time < deadline ? min(nextPoll, deadline) : nil
            case .canceled: return nil
            }
        }
    }
}

private final class BluetoothMicHoldWorker: @unchecked Sendable {
    private typealias Publish = @MainActor @Sendable () -> Void

    private struct Session {
        var request: BluetoothMicHoldRequest
        let connection: any BluetoothMicHoldConnection
        let publish: Publish
    }

    private let hardware: any BluetoothMicHoldHardware
    private let queue: DispatchQueue
    private let now: @Sendable () -> DispatchTime
    private let physicalHold = OSAllocatedUnfairLock(initialState: Optional<BluetoothMicHoldRequest>.none)
    private var session: Session?
    private var timer: DispatchSourceTimer?

    var isHolding: Bool { physicalHold.withLock { $0 != nil } }

    func holds(_ deviceUID: String) -> Bool {
        guard let held = physicalHold.withLock({ $0 }), held.deviceUID == deviceUID else { return false }
        return held.nextCheck(at: now()) != nil
    }

    init(hardware: any BluetoothMicHoldHardware, queue: DispatchQueue, now: @escaping @Sendable () -> DispatchTime) {
        self.hardware = hardware
        self.queue = queue
        self.now = now
    }

    func arm(_ request: BluetoothMicHoldRequest, publish: @escaping @MainActor @Sendable () -> Void) {
        queue.async { self.start(request, publish: publish) }
    }

    func refresh() {
        queue.async { self.checkSession() }
    }

    func cancel() {
        queue.async { self.closeSession() }
    }

    private func start(_ request: BluetoothMicHoldRequest, publish: @escaping Publish) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let session, session.request.deviceUID == request.deviceUID,
            session.request.requiresSystemDefault == request.requiresSystemDefault,
            session.request.nextCheck(at: now()) != nil, request.nextCheck(at: now()) != nil
        {
            self.session?.request = request
            physicalHold.withLock { $0 = request }
            checkSession()
            return
        }
        if request.isLive {
            closeSession()
        }
        guard request.isLive,
            let connection = hardware.open(
                deviceUID: request.deviceUID, requiresSystemDefault: request.requiresSystemDefault,
                mayStart: { request.isLive })
        else { return }
        guard request.isLive, connection.canContinue(), request.isLive else {
            connection.close()
            return
        }

        session = Session(request: request, connection: connection, publish: publish)
        physicalHold.withLock { $0 = request }
        DispatchQueue.main.async { publish() }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        self.timer = timer
        timer.setEventHandler { [weak self] in self?.checkSession() }
        timer.activate()
        scheduleCheck(for: request)
    }

    private func checkSession() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session else { return }
        guard session.request.nextCheck(at: now()) != nil, session.connection.canContinue() else {
            closeSession()
            return
        }
        scheduleCheck(for: session.request)
    }

    private func scheduleCheck(for request: BluetoothMicHoldRequest) {
        let time = now()
        guard let nextCheck = request.nextCheck(at: time) else {
            closeSession()
            return
        }
        let delay = Int(nextCheck.uptimeNanoseconds - time.uptimeNanoseconds)
        timer?.schedule(deadline: .now() + .nanoseconds(delay))
    }

    private func closeSession() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session else { return }
        timer?.cancel()
        timer = nil
        self.session = nil
        session.connection.close()
        physicalHold.withLock { $0 = nil }
        let publish = session.publish
        DispatchQueue.main.async { publish() }
    }
}
