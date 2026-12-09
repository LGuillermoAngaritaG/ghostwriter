import Foundation
import GWCore
import os
import Synchronization

/// Writes suggestions and drafts with a model behind an HTTP API: OpenAI, Anthropic, or a server on this Mac such
/// as Ollama, LM Studio or llama.cpp. Only one inline request runs at a time, and a newer one replaces it.
public final class RemoteEngine: TextGenerator {
    private let session: URLSession
    private let debounce: Duration
    private let endpointSlot = Mutex<RemoteEndpoint?>(nil)
    private let inlineTask = Mutex<Task<Void, Never>?>(nil)
    private let failureHandler = Mutex<(@Sendable (RemoteError, RemoteEndpoint) -> Void)?>(nil)
    private let log = Logger.gw("remote")

    /// `debounce` waits for a pause in typing before an inline request, so each keystroke does not cost a request.
    public init(session: URLSession = RemoteEngine.makeSession(), debounce: Duration = .milliseconds(150)) {
        self.session = session
        self.debounce = debounce
    }

    public func configure(_ endpoint: RemoteEndpoint?) {
        cancel()
        endpointSlot.withLock { $0 = endpoint }
    }

    public var endpoint: RemoteEndpoint? { endpointSlot.withLock { $0 } }

    /// Called for failures the user has to fix: a rejected key or an unknown model. The endpoint is the one the
    /// request used, so a late answer for old settings can be told apart from the current ones.
    public func onPersistentFailure(_ handler: (@Sendable (RemoteError, RemoteEndpoint) -> Void)?) {
        failureHandler.withLock { $0 = handler }
    }

    // MARK: TextGenerator

    public func suggestions(for request: CompletionRequest) -> SuggestionSubscription {
        let (updates, continuation) = AsyncStream.makeStream(of: SuggestionUpdate.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task { [debounce] in
            defer { continuation.finish() }
            guard let endpoint = self.endpoint else { return }
            do {
                try await Task.sleep(for: debounce)
                let started = ContinuousClock.now
                let candidates = try await self.candidates(for: request, endpoint: endpoint)
                guard !Task.isCancelled else { return }
                continuation.yield(SuggestionUpdate(
                    candidates: candidates, isFinal: true, milliseconds: started.duration(to: .now).milliseconds, reused: false
                ))
            } catch {
                self.report(error, endpoint: endpoint)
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

    public func complete(_ request: CompletionRequest, onPartial: (@Sendable (String) -> Void)?) async throws -> [Candidate] {
        guard let endpoint else { throw InferenceError.notLoaded }
        do {
            return try await candidates(for: request, endpoint: endpoint)
        } catch {
            report(error, endpoint: endpoint)
            throw error
        }
    }

    public func cancel() {
        inlineTask.withLock { slot in
            slot?.cancel()
            slot = nil
        }
    }

    /// Sends one short request and returns the suggestion, so the settings can show that the server answers.
    public func check() async throws -> String {
        let request = CompletionRequest(
            prompt: "I am typing on my Mac.\n\nWhat I am writing:\n\nThanks for the update, I will ", maxWords: 6
        )
        guard let endpoint else { throw InferenceError.notLoaded }
        return try await candidates(for: request, endpoint: endpoint).first?.text ?? ""
    }

    // MARK: HTTP

    private func candidates(for request: CompletionRequest, endpoint: RemoteEndpoint) async throws -> [Candidate] {
        let reply = try await send(RemoteWire.urlRequest(for: request, endpoint: endpoint), api: endpoint.api, hasKey: !endpoint.apiKey.isEmpty)
        guard let text = RemoteWire.suggestion(from: reply, for: request, api: endpoint.api) else { return [] }
        return [Candidate(text: text, score: 0)]
    }

    private func send(_ urlRequest: URLRequest, api: RemoteAPI, hasKey: Bool) async throws -> String {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RemoteError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw RemoteError.unreadableResponse }
        switch http.statusCode {
        case 200..<300: return try RemoteWire.text(from: data, api: api)
        case 401, 403: throw hasKey ? RemoteError.unauthorized : .missingKey
        case 404: throw RemoteError.notFound
        case 429: throw RemoteError.rateLimited
        default: throw RemoteError.server(status: http.statusCode)
        }
    }

    private func report(_ error: any Error, endpoint: RemoteEndpoint) {
        guard !(error is CancellationError) else { return }
        let remote = error as? RemoteError
        log.error("Remote request failed: \(error.localizedDescription, privacy: .public)")
        switch remote {
        case .unauthorized, .missingKey, .notFound:
            if let remote, let handler = failureHandler.withLock({ $0 }) { handler(remote, endpoint) }
        default:
            break
        }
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
