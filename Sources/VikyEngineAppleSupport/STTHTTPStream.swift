import Foundation
import Synchronization
import VikyEngineCore

package struct StreamedHTTPResponse: Sendable {
    package let contentType: String?
    package let chunks: AsyncThrowingStream<Data, any Error>
    package let markFirstSound: @Sendable () -> Void

    package init(
        contentType: String?,
        chunks: AsyncThrowingStream<Data, any Error>,
        markFirstSound: @escaping @Sendable () -> Void = {}
    ) {
        self.contentType = contentType
        self.chunks = chunks
        self.markFirstSound = markFirstSound
    }
}

extension STTHTTP {
    package static func stream(
        _ request: URLRequest, timeout: Duration, module: ModuleKind,
        retriesStaleConnection: Bool = true, followsRedirects: Bool = true
    ) async throws -> StreamedHTTPResponse {
        let endpoint = Redaction.url(request.url?.absoluteString ?? "the endpoint")
        let replayable: Bool? = retriesStaleConnection ? nil : false
        do {
            return try await streamAttempt(
                request, timeout: timeout, module: module, followsRedirects: followsRedirects,
                endpoint: endpoint, replayable: replayable)
        } catch let error where retriesStaleConnection && isStaleConnection(error) {
            do {
                return try await streamAttempt(
                    request, timeout: timeout, module: module, followsRedirects: followsRedirects,
                    endpoint: endpoint, replayable: replayable)
            } catch let failure as EngineFailure {
                throw failure
            } catch {
                throw transportFailure(error, endpoint: endpoint, module: module, retryable: replayable)
            }
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw transportFailure(error, endpoint: endpoint, module: module, retryable: replayable)
        }
    }

    package static func streamSender(
        for module: ModuleKind, retriesStaleConnection: Bool = true, followsRedirects: Bool = true
    ) -> @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse {
        { request, timeout in
            try await stream(
                request, timeout: timeout, module: module,
                retriesStaleConnection: retriesStaleConnection, followsRedirects: followsRedirects)
        }
    }

    private static func streamAttempt(
        _ request: URLRequest, timeout: Duration, module: ModuleKind, followsRedirects: Bool,
        endpoint: String, replayable: Bool?
    ) async throws -> StreamedHTTPResponse {
        let (configuredRequest, configuration) = configuredAttempt(request, timeout: timeout + .seconds(5))
        let driver = StreamSessionDriver(
            requestBytes: request.httpBody?.count ?? 0, timeout: timeout, module: module,
            followsRedirects: followsRedirects, endpoint: endpoint, replayable: replayable)
        let session = URLSession(configuration: configuration, delegate: driver, delegateQueue: nil)
        let dataTask = session.dataTask(with: configuredRequest)
        return try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { continuation in
                    driver.start(session: session, task: dataTask, ready: continuation)
                }
            },
            onCancel: {
                driver.cancel()
            })
    }
}

private final class StreamSessionDriver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let errorBodyLimit = 65_536

    private enum Phase {
        case awaitingFirstByte(CheckedContinuation<StreamedHTTPResponse, any Error>)
        case bufferingError(CheckedContinuation<StreamedHTTPResponse, any Error>, HTTPURLResponse, Data)
        case streaming(AsyncThrowingStream<Data, any Error>.Continuation)
        case done
    }

    private struct State {
        var phase: Phase = .done
        var session: URLSession?
        var task: URLSessionDataTask?
        var response: HTTPURLResponse?
        var timeoutTask: Task<Void, Never>?
        var hasFirstSound = false
        var deadlineExceeded = false
        var cancelled = false
    }

    private let requestBytes: Int
    private let timeout: Duration
    private let module: ModuleKind
    private let followsRedirects: Bool
    private let endpoint: String
    private let replayable: Bool?
    private let state = Mutex(State())

    init(
        requestBytes: Int, timeout: Duration, module: ModuleKind, followsRedirects: Bool,
        endpoint: String, replayable: Bool?
    ) {
        self.requestBytes = requestBytes
        self.timeout = timeout
        self.module = module
        self.followsRedirects = followsRedirects
        self.endpoint = endpoint
        self.replayable = replayable
    }

    func start(
        session: URLSession, task: URLSessionDataTask,
        ready: CheckedContinuation<StreamedHTTPResponse, any Error>
    ) {
        let shouldCancel = state.withLock { state -> Bool in
            if state.cancelled { return true }
            state.session = session
            state.task = task
            state.phase = .awaitingFirstByte(ready)
            return false
        }
        if shouldCancel {
            task.cancel()
            session.invalidateAndCancel()
            ready.resume(throwing: CancellationError())
            return
        }
        armTimeout()
        task.resume()
    }

    func cancel() {
        let teardown = state.withLock {
            state -> (
                URLSession?, URLSessionDataTask?, Task<Void, Never>?,
                CheckedContinuation<StreamedHTTPResponse, any Error>?,
                AsyncThrowingStream<Data, any Error>.Continuation?
            ) in
            state.cancelled = true
            let session = state.session
            let task = state.task
            let timer = state.timeoutTask
            state.session = nil
            state.task = nil
            state.timeoutTask = nil
            let ready: CheckedContinuation<StreamedHTTPResponse, any Error>?
            let stream: AsyncThrowingStream<Data, any Error>.Continuation?
            switch state.phase {
            case .awaitingFirstByte(let continuation), .bufferingError(let continuation, _, _):
                ready = continuation
                stream = nil
            case .streaming(let continuation):
                ready = nil
                stream = continuation
            case .done:
                ready = nil
                stream = nil
            }
            state.phase = .done
            return (session, task, timer, ready, stream)
        }
        teardown.2?.cancel()
        teardown.1?.cancel()
        teardown.0?.invalidateAndCancel()
        teardown.3?.resume(throwing: CancellationError())
        teardown.4?.finish(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(followsRedirects ? request : nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            let failure = EngineFailure(
                module: module, kind: .recoverable, code: "bad-response",
                message: "\(endpoint) answered with a non-HTTP response")
            let ready = failBeforeStream(with: failure)
            completionHandler(.cancel)
            ready?.resume(throwing: failure)
            return
        }
        let allow = state.withLock { state -> Bool in
            switch state.phase {
            case .awaitingFirstByte(let ready):
                state.response = http
                if (200..<300).contains(http.statusCode) == false {
                    state.phase = .bufferingError(ready, http, Data())
                }
                return true
            default:
                return false
            }
        }
        completionHandler(allow ? .allow : .cancel)
    }

    func markFirstSound() {
        let shouldArm = state.withLock { state -> Bool in
            guard case .done = state.phase else {
                state.hasFirstSound = true
                return true
            }
            return false
        }
        if shouldArm { armTimeout() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.isEmpty == false else { return }
        enum Action {
            case deliverFirst(CheckedContinuation<StreamedHTTPResponse, any Error>, String?)
            case yield(AsyncThrowingStream<Data, any Error>.Continuation)
            case ignore
        }
        let (action, rearm): (Action, Bool) = state.withLock { state in
            let rearm = state.hasFirstSound
            switch state.phase {
            case .awaitingFirstByte(let ready):
                let contentType = state.response?.value(forHTTPHeaderField: "Content-Type")
                return (.deliverFirst(ready, contentType), rearm)
            case .bufferingError(let ready, let http, var body):
                let remaining = max(0, Self.errorBodyLimit - body.count)
                if remaining > 0 { body.append(data.prefix(remaining)) }
                state.phase = .bufferingError(ready, http, body)
                return (.ignore, false)
            case .streaming(let continuation):
                return (.yield(continuation), rearm)
            case .done:
                return (.ignore, false)
            }
        }
        if rearm { armTimeout() }
        switch action {
        case .deliverFirst(let ready, let contentType):
            let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            continuation.onTermination = { [weak self] _ in self?.cancel() }
            let attached = state.withLock { state -> Bool in
                guard case .awaitingFirstByte = state.phase else { return false }
                state.phase = .streaming(continuation)
                return true
            }
            guard attached else {
                continuation.finish()
                return
            }
            continuation.yield(data)
            ready.resume(
                returning: StreamedHTTPResponse(
                    contentType: contentType, chunks: chunks,
                    markFirstSound: { [weak self] in self?.markFirstSound() }))
        case .yield(let continuation):
            continuation.yield(data)
        case .ignore:
            break
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        enum Completion {
            case finishReadyEmpty(CheckedContinuation<StreamedHTTPResponse, any Error>, String?)
            case failReady(CheckedContinuation<StreamedHTTPResponse, any Error>, any Error)
            case finishStream(AsyncThrowingStream<Data, any Error>.Continuation, (any Error)?)
            case none
        }
        let (completion, timer, ownedSession): (Completion, Task<Void, Never>?, URLSession?) = state.withLock { state in
            let timer = state.timeoutTask
            let ownedSession = state.session
            state.timeoutTask = nil
            state.session = nil
            state.task = nil
            let effectiveError: (any Error)? =
                if state.cancelled {
                    CancellationError()
                } else if state.deadlineExceeded {
                    STTHTTP.DeadlineExceeded()
                } else {
                    error
                }
            let result: Completion
            switch state.phase {
            case .awaitingFirstByte(let ready):
                if let effectiveError {
                    result = .failReady(ready, effectiveError)
                } else {
                    result = .finishReadyEmpty(ready, state.response?.value(forHTTPHeaderField: "Content-Type"))
                }
            case .bufferingError(let ready, let http, let body):
                if let effectiveError, state.cancelled || state.deadlineExceeded {
                    result = .failReady(ready, effectiveError)
                } else {
                    let failure = STTHTTP.failure(
                        status: http.statusCode, body: body,
                        retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                        endpoint: endpoint, requestBytes: requestBytes, module: module)
                    result = .failReady(ready, failure)
                }
            case .streaming(let continuation):
                if let effectiveError {
                    let mapped = STTHTTP.transportFailure(
                        effectiveError, endpoint: endpoint, module: module, retryable: replayable)
                    result = .finishStream(continuation, mapped)
                } else {
                    result = .finishStream(continuation, nil)
                }
            case .done:
                result = .none
            }
            state.phase = .done
            return (result, timer, ownedSession)
        }
        timer?.cancel()
        ownedSession?.finishTasksAndInvalidate()
        switch completion {
        case .finishReadyEmpty(let ready, let contentType):
            let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            continuation.finish()
            ready.resume(returning: StreamedHTTPResponse(contentType: contentType, chunks: chunks))
        case .failReady(let ready, let failure):
            ready.resume(throwing: failure)
        case .finishStream(let continuation, let failure):
            if let failure {
                continuation.finish(throwing: failure)
            } else {
                continuation.finish()
            }
        case .none:
            break
        }
    }

    private func armTimeout() {
        let timeout = self.timeout
        let previous = state.withLock { state -> Task<Void, Never>? in
            guard case .done = state.phase else {
                let old = state.timeoutTask
                state.timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    self?.fireTimeout()
                }
                return old
            }
            return nil
        }
        previous?.cancel()
    }

    private func fireTimeout() {
        let taskToCancel = state.withLock { state -> URLSessionDataTask? in
            guard case .done = state.phase else {
                state.deadlineExceeded = true
                return state.task
            }
            return nil
        }
        taskToCancel?.cancel()
    }

    private func failBeforeStream(
        with failure: any Error
    ) -> CheckedContinuation<StreamedHTTPResponse, any Error>? {
        let (ready, timer, session) = state.withLock {
            state -> (CheckedContinuation<StreamedHTTPResponse, any Error>?, Task<Void, Never>?, URLSession?) in
            let timer = state.timeoutTask
            let session = state.session
            state.timeoutTask = nil
            state.session = nil
            state.task = nil
            let ready: CheckedContinuation<StreamedHTTPResponse, any Error>?
            switch state.phase {
            case .awaitingFirstByte(let continuation), .bufferingError(let continuation, _, _):
                ready = continuation
            case .streaming, .done:
                ready = nil
            }
            state.phase = .done
            return (ready, timer, session)
        }
        timer?.cancel()
        session?.invalidateAndCancel()
        return ready
    }
}
