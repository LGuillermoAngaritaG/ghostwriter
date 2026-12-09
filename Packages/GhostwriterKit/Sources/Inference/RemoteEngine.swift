import Foundation
import GWCore
import os
import Synchronization

/// Writes suggestions and drafts with a model behind an HTTP API: OpenAI, Anthropic, or a server on this Mac such
/// as Ollama, LM Studio or llama.cpp. The endpoint is fixed when the engine is made, so a request goes only to the
/// server it was approved for; new settings get a new engine. Only one inline request runs at a time, and a newer
/// one replaces it.
public final class RemoteEngine: TextGenerator {
    public let endpoint: RemoteEndpoint
    private let session: URLSession
    let debounce: Duration
    private let onFailure: @Sendable (RemoteError) -> Void
    private let inlineTask = Mutex<Task<Void, Never>?>(nil)
    private let health = Mutex(Health())
    private let log = Logger.gw("remote")

    /// Failures in a row, such as a busy or stopped server, before the user is told.
    public static let failuresBeforeReport = 3

    private struct Health {
        var failures = 0
        var pausedUntil: ContinuousClock.Instant?
        /// A failure only the user can fix. Nothing is sent until the settings change.
        var stopped: RemoteError?
        /// The server refused the optional fields once, so requests go without them.
        var plainBody = false
    }

    /// `debounce` waits for a pause in typing before an inline request, so each keystroke does not cost a request.
    /// A paid cloud server waits longer than a server on this Mac. `onFailure` gets each failure only the user can
    /// fix, and other failures once they repeat.
    public init(
        endpoint: RemoteEndpoint, session: URLSession = RemoteEngine.makeSession(), debounce: Duration? = nil,
        onFailure: @escaping @Sendable (RemoteError) -> Void = { _ in }
    ) {
        self.endpoint = endpoint
        self.session = session
        self.debounce = debounce ?? (endpoint.isOnThisMac ? .milliseconds(150) : .milliseconds(350))
        self.onFailure = onFailure
    }

    // MARK: TextGenerator

    public func suggestions(for request: CompletionRequest) -> SuggestionSubscription {
        let (updates, continuation) = AsyncStream.makeStream(of: SuggestionUpdate.self, bufferingPolicy: .bufferingNewest(1))
        let mayAsk = health.withLock { health in
            health.stopped == nil && health.pausedUntil.map { ContinuousClock.now >= $0 } != false
        }
        let task = Task { [debounce] in
            defer { continuation.finish() }
            guard mayAsk else { return }
            do {
                try await Task.sleep(for: debounce)
                let started = ContinuousClock.now
                let candidates = try await self.candidates(for: request)
                guard !Task.isCancelled else { return }
                continuation.yield(SuggestionUpdate(
                    candidates: candidates, isFinal: true, milliseconds: started.duration(to: .now).milliseconds, reused: false
                ))
            } catch {
                self.report(error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        let previous = inlineTask.withLock { slot in
            defer { slot = task }
            return slot
        }
        previous?.cancel()
        return SuggestionSubscription(id: 0, updates: updates)
    }

    /// Drafts are asked for by the user, so they do not wait out a pause after failures.
    public func complete(_ request: CompletionRequest, onPartial: (@Sendable (String) -> Void)?) async throws -> [Candidate] {
        if let stopped = health.withLock({ $0.stopped }) { throw stopped }
        do {
            return try await candidates(for: request)
        } catch {
            report(error)
            throw error
        }
    }

    public func cancel() {
        inlineTask.withLock { slot in
            slot?.cancel()
            slot = nil
        }
    }

    /// Sends one short request and returns the suggestion, so the settings can show that the server answers. It
    /// is sent even after a failure, so the user can check a fix. A failure counts like any other, so a rejected key
    /// found by a test stops suggestions too.
    public func check() async throws -> String {
        let request = CompletionRequest(
            prompt: "I am typing on my Mac.\n\nWhat I am writing:\n\nThanks for the update, I will ", maxWords: 6
        )
        do {
            return try await candidates(for: request).first?.text ?? ""
        } catch {
            report(error)
            throw error
        }
    }

    // MARK: HTTP

    private func candidates(for request: CompletionRequest) async throws -> [Candidate] {
        guard endpoint.mayReceiveText else { throw RemoteError.missingKey }
        let plain = health.withLock { $0.plainBody }
        let reply: String
        do {
            reply = try await send(RemoteWire.urlRequest(for: request, endpoint: endpoint, plain: plain))
        } catch RemoteError.server(status: 400) where !plain && RemoteWire.hasPlainForm(endpoint.api) {
            // Older models and some servers refuse a field such as `effort`: the same request without it. Later
            // requests leave it out even when this one fails, so a server that refuses every request gets each once.
            health.withLock { $0.plainBody = true }
            reply = try await send(RemoteWire.urlRequest(for: request, endpoint: endpoint, plain: true))
        }
        health.withLock { health in
            health.failures = 0
            health.pausedUntil = nil
        }
        guard let text = RemoteWire.suggestion(from: reply, for: request, api: endpoint.api) else { return [] }
        return [Candidate(text: text, score: 0)]
    }

    /// The body of an error reply is never read: it is not shown or logged.
    private func send(_ urlRequest: URLRequest) async throws -> String {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: urlRequest)
        } catch {
            throw Self.transportError(error)
        }
        guard let http = response as? HTTPURLResponse else { throw RemoteError.unreadableResponse }
        switch http.statusCode {
        case 200..<300:
            return try RemoteWire.text(from: try await Self.body(of: bytes, expectedLength: response.expectedContentLength), api: endpoint.api)
        case 401, 403: throw endpoint.apiKey.isEmpty ? RemoteError.missingKey : .unauthorized
        case 404: throw RemoteError.notFound
        case 429: throw RemoteError.rateLimited
        default: throw RemoteError.server(status: http.statusCode)
        }
    }

    /// Reads at most `RemoteWire.maxReplyBytes`: a longer reply is refused while it arrives, not after.
    private static func body(of bytes: URLSession.AsyncBytes, expectedLength: Int64) async throws -> Data {
        guard expectedLength <= Int64(RemoteWire.maxReplyBytes) else { throw RemoteError.unreadableResponse }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                guard data.count <= RemoteWire.maxReplyBytes else { throw RemoteError.unreadableResponse }
            }
        } catch let error as RemoteError {
            throw error
        } catch {
            throw transportError(error)
        }
        return data
    }

    private static func transportError(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        if let error = error as? URLError, error.code == .cancelled { return CancellationError() }
        return RemoteError.unreachable
    }

    /// A failure the user must fix stops the engine. Other failures pause inline requests for 1, 2, 4 and up to 60
    /// seconds, so a busy or stopped server does not get a request at every pause in typing.
    private func report(_ error: any Error) {
        guard !(error is CancellationError) else { return }
        let remote = error as? RemoteError ?? .unreadableResponse
        log.error("Remote request failed: \(remote.localizedDescription, privacy: .public)")
        let tellUser = health.withLock { health in
            if remote.needsUser {
                health.stopped = remote
                return true
            }
            health.failures += 1
            health.pausedUntil = ContinuousClock.now + .seconds(min(60, 1 << min(health.failures - 1, 6)))
            return health.failures >= Self.failuresBeforeReport
        }
        if tellUser { onFailure(remote) }
    }

    /// No cache, cookies or redirects: the prompt holds the user's text, and a redirect could carry the key to
    /// another host.
    public static func makeSession(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 120
        return URLSession(configuration: configuration, delegate: RedirectRefuser(), delegateQueue: nil)
    }
}

final class RedirectRefuser: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
