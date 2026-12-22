import Foundation
import Synchronization
import VikyEngineAppleSupport
import VikyEngineCore

struct CloudHTTPStream: Sendable {
    let contentType: String?
    let chunks: AsyncThrowingStream<Data, any Error>
    let markFirstSound: @Sendable () -> Void

    init(
        contentType: String?,
        chunks: AsyncThrowingStream<Data, any Error>,
        markFirstSound: @escaping @Sendable () -> Void = {}
    ) {
        self.contentType = contentType
        self.chunks = chunks
        self.markFirstSound = markFirstSound
    }
}

enum CloudSpeechHTTP {
    private struct DeadlineExceeded: Error {}

    static func streamOnce(_ request: URLRequest, timeout: Duration) async throws -> CloudHTTPStream {
        let endpoint = Redaction.url(request.url?.absoluteString ?? "the endpoint")
        let (seconds, attoseconds) = timeout.components
        let interval = Double(seconds) + Double(attoseconds) / 1_000_000_000_000_000_000 + 5
        var configuredRequest = request
        configuredRequest.timeoutInterval = interval
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = interval

        let driver = Driver(
            requestBytes: request.httpBody?.count ?? 0, timeout: timeout, endpoint: endpoint)
        let session = URLSession(configuration: configuration, delegate: driver, delegateQueue: nil)
        let dataTask = session.dataTask(with: configuredRequest)
        do {
            return try await withTaskCancellationHandler(
                operation: {
                    try await withCheckedThrowingContinuation { continuation in
                        driver.start(session: session, task: dataTask, ready: continuation)
                    }
                },
                onCancel: {
                    driver.cancel()
                })
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw Self.transportFailure(error, endpoint: endpoint)
        }
    }

    private static func transportFailure(_ error: any Error, endpoint: String) -> any Error {
        if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError {
            return CancellationError()
        }
        if error is DeadlineExceeded {
            return EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-timeout",
                message: "\(endpoint) did not answer in time — check the connection and try again",
                retryable: false)
        }
        let underlying = error as NSError
        return EngineFailure(
            module: .tts, kind: .recoverable, code: "network",
            message: "the request to \(endpoint) failed before a response arrived",
            underlying: "\(underlying.domain) \(underlying.code)", retryable: false)
    }

    private static func statusFailure(
        status: Int, body: Data, retryAfter: String?, endpoint: String, requestBytes: Int
    ) -> EngineFailure {
        var message = Redaction.message(STTHTTP.providerErrorMessage(from: body) ?? snippet(body) ?? "")
        if message.isEmpty {
            switch status {
            case 401, 403:
                message = "\(endpoint) rejected the API key (HTTP \(status))"
            case 413:
                message =
                    "\(endpoint) rejected a \(requestBytes)-byte upload as too large (HTTP 413) — "
                    + "its own ceiling is lower than the one this adapter enforces"
            case 415:
                message = "\(endpoint) does not decode the container this upload was sent in (HTTP 415)"
            case 429:
                message = "rate limited — try again shortly"
            case 500..<600:
                message = "\(endpoint) is having trouble (HTTP \(status))"
            default:
                message = "\(endpoint) answered HTTP \(status)"
            }
        }
        if status == 429,
            let seconds = retryAfter.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) })
        {
            message += " (retry in \(seconds)s)"
        }
        let retryAfterSeconds = Self.retryAfterSeconds(retryAfter)
        return EngineFailure(
            module: .tts, kind: .recoverable, code: "http-\(status)", message: message,
            underlying: snippet(body), retryAfterSeconds: retryAfterSeconds,
            retryable: isTransient(status: status, body: body))
    }

    private static let quotaMarkers = [
        "insufficient_quota", "quota_exceeded", "credit_balance", "spend_limit", "billing_hard_limit",
        "exceeded your current quota",
    ]

    private static func isTransient(status: Int, body: Data) -> Bool {
        switch status {
        case 429:
            let text = String(decoding: body, as: UTF8.self).lowercased()
            return quotaMarkers.contains { text.contains($0) } == false
        case 408, 498, 500..<600:
            return true
        default:
            return false
        }
    }

    private static func retryAfterSeconds(_ header: String?) -> Double? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), value.isEmpty == false else { return nil }
        if value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) {
            guard let seconds = Double(value), seconds.isFinite else { return nil }
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSinceNow)
    }

    private static func snippet(_ data: Data, characterLimit: Int = 300) -> String? {
        guard data.isEmpty == false else { return nil }
        let byteLimit = characterLimit * 4
        var text = String(decoding: data.prefix(byteLimit), as: UTF8.self)
        while text.last == "\u{FFFD}" { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let truncated = data.count > byteLimit || text.count > characterLimit
        if text.count > characterLimit { text = String(text.prefix(characterLimit)) }
        let redacted = Redaction.message(text)
        guard redacted.isEmpty == false else { return nil }
        return truncated ? redacted + "…" : redacted
    }

    private final class Driver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let errorBodyLimit = 65_536

        private enum Phase {
            case awaitingFirstByte(CheckedContinuation<CloudHTTPStream, any Error>)
            case bufferingError(CheckedContinuation<CloudHTTPStream, any Error>, HTTPURLResponse, Data)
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
        private let endpoint: String
        private let state = Mutex(State())

        init(requestBytes: Int, timeout: Duration, endpoint: String) {
            self.requestBytes = requestBytes
            self.timeout = timeout
            self.endpoint = endpoint
        }

        func start(
            session: URLSession, task: URLSessionDataTask,
            ready: CheckedContinuation<CloudHTTPStream, any Error>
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
                    CheckedContinuation<CloudHTTPStream, any Error>?,
                    AsyncThrowingStream<Data, any Error>.Continuation?
                ) in
                state.cancelled = true
                let session = state.session
                let task = state.task
                let timer = state.timeoutTask
                state.session = nil
                state.task = nil
                state.timeoutTask = nil
                let ready: CheckedContinuation<CloudHTTPStream, any Error>?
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
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                let failure = EngineFailure(
                    module: .tts, kind: .recoverable, code: "bad-response",
                    message: "\(endpoint) answered with a non-HTTP response")
                let ready = failBeforeStream()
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
                case deliverFirst(CheckedContinuation<CloudHTTPStream, any Error>, String?)
                case yield(AsyncThrowingStream<Data, any Error>.Continuation)
                case ignore
            }
            let (action, rearm): (Action, Bool) = state.withLock { state in
                let rearm = state.hasFirstSound
                switch state.phase {
                case .awaitingFirstByte(let ready):
                    return (.deliverFirst(ready, state.response?.value(forHTTPHeaderField: "Content-Type")), rearm)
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
                    returning: CloudHTTPStream(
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
                case finishReadyEmpty(CheckedContinuation<CloudHTTPStream, any Error>, String?)
                case failReady(CheckedContinuation<CloudHTTPStream, any Error>, any Error)
                case finishStream(AsyncThrowingStream<Data, any Error>.Continuation, (any Error)?)
                case none
            }
            let (completion, timer, ownedSession): (Completion, Task<Void, Never>?, URLSession?) = state.withLock {
                state in
                let timer = state.timeoutTask
                let ownedSession = state.session
                state.timeoutTask = nil
                state.session = nil
                state.task = nil
                let effectiveError: (any Error)? =
                    if state.cancelled {
                        CancellationError()
                    } else if state.deadlineExceeded {
                        DeadlineExceeded()
                    } else {
                        error
                    }
                let result: Completion
                switch state.phase {
                case .awaitingFirstByte(let ready):
                    if let effectiveError {
                        result = .failReady(ready, effectiveError)
                    } else {
                        result = .finishReadyEmpty(
                            ready, state.response?.value(forHTTPHeaderField: "Content-Type"))
                    }
                case .bufferingError(let ready, let http, let body):
                    if let effectiveError, state.cancelled || state.deadlineExceeded {
                        result = .failReady(ready, effectiveError)
                    } else {
                        let failure = CloudSpeechHTTP.statusFailure(
                            status: http.statusCode, body: body,
                            retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                            endpoint: endpoint, requestBytes: requestBytes)
                        result = .failReady(ready, failure)
                    }
                case .streaming(let continuation):
                    if let effectiveError {
                        result = .finishStream(
                            continuation, CloudSpeechHTTP.transportFailure(effectiveError, endpoint: endpoint))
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
                ready.resume(returning: CloudHTTPStream(contentType: contentType, chunks: chunks))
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
                        do { try await Task.sleep(for: timeout) } catch { return }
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

        private func failBeforeStream() -> CheckedContinuation<CloudHTTPStream, any Error>? {
            let (ready, timer, session) = state.withLock {
                state -> (CheckedContinuation<CloudHTTPStream, any Error>?, Task<Void, Never>?, URLSession?) in
                let timer = state.timeoutTask
                let session = state.session
                state.timeoutTask = nil
                state.session = nil
                state.task = nil
                let ready: CheckedContinuation<CloudHTTPStream, any Error>?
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
}
