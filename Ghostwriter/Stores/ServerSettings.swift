import Foundation
import GWCore
import Inference
import Observation
import os

/// The Server source: the settings being edited in Settings > Model, and the engine that uses the applied ones. API,
/// address, model and key apply together, so text never goes to a server with half of its settings.
@Observable
final class ServerSettings {
    enum Phase: Equatable {
        case idle, testing
        case worked(String)
        case failed(String)
    }

    private static let log = Logger.gw("ServerSettings")

    /// The address follows the API while it is empty or another API's default.
    var api = RemoteAPI.openAIChat {
        didSet {
            if address.isEmpty || RemoteAPI.allCases.map(\.defaultBaseURL).contains(address) { address = api.defaultBaseURL }
            phase = .idle
        }
    }
    /// A key typed for one server must not be saved for another, so a new host clears it.
    var address = "" {
        didSet {
            guard Self.host(of: oldValue) != Self.host(of: address) else { return }
            key = ""
            refreshSavedKey()
        }
    }
    var model = ""
    var key = ""
    private(set) var hasSavedKey = false
    private(set) var phase = Phase.idle
    /// The engine for the applied settings, made anew for each change of them. Nil while the local model writes.
    var engine: RemoteEngine?

    let keys: any APIKeyStore
    let session = RemoteEngine.makeSession()

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let appState: AppState
    @ObservationIgnored private var testTask: Task<Void, Never>?

    init(preferences: Preferences, appState: AppState, keys: any APIKeyStore = KeychainAPIKeyStore()) {
        self.preferences = preferences
        self.appState = appState
        self.keys = keys
    }

    /// The keychain account of the address: its host and port.
    var host: String? { Self.host(of: address) }

    var isEdited: Bool {
        preferences.modelSource != .server || api != preferences.remoteAPI || address != preferences.remoteBaseURL
            || model != preferences.remoteModel || !key.isEmpty
    }

    /// Starts editing from the settings in use.
    func load() {
        testTask?.cancel()
        api = preferences.remoteAPI
        address = preferences.remoteBaseURL
        model = preferences.remoteModel
        key = ""
        phase = .idle
        refreshSavedKey()
    }

    func use(_ preset: ServerPreset) {
        api = preset.api
        address = preset.address
        phase = .idle
    }

    /// Checks the settings, saves a new key for the server's host, then applies API, address and model together and
    /// puts the server in use. A server that is not on this Mac needs a key before anything is applied.
    func apply() {
        let newKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint: RemoteEndpoint
        do {
            endpoint = try RemoteEndpoint(api: api, baseURL: address, model: model, apiKey: newKey)
            if newKey.isEmpty, !endpoint.isOnThisMac, try !keys.hasKey(for: endpoint.host) {
                throw RemoteError.missingKey
            }
            if !newKey.isEmpty { try keys.save(newKey, for: endpoint.host) }
        } catch {
            fail("Applying the server settings", error)
            return
        }
        if !newKey.isEmpty { appState.remoteRevision += 1 }
        preferences.remoteBaseURL = address.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.remoteModel = endpoint.model
        preferences.remoteAPI = api
        preferences.modelSource = .server
        load()
    }

    func removeKey() {
        guard let host else { return }
        do {
            try keys.delete(for: host)
            appState.remoteRevision += 1
            phase = .idle
        } catch {
            fail("Removing the API key", error)
        }
        refreshSavedKey()
    }

    /// Deletes the key of every server, as Reset does.
    func deleteAllKeys() throws {
        defer { load() }
        try keys.deleteAll()
        appState.remoteRevision += 1
    }

    /// Tests the settings in use. A result that arrives after they changed is about other settings, so it is
    /// dropped. A test that works after a failure puts the server back in use.
    func test() {
        guard phase != .testing else { return }
        guard let engine else {
            switch appState.modelStatus {
            case .failed(let reason): phase = .failed(reason)
            case .unloadedWhileOff: phase = .failed("Suggestions are off everywhere. Turn them on to test the server.")
            default: break
            }
            return
        }
        phase = .testing
        testTask = Task {
            let result: Phase
            do {
                let text = try await engine.check()
                result = text.isEmpty ? .failed("The server answered without a suggestion.") : .worked("Works: \u{201C}\(text)\u{201D}")
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled, self.engine === engine, !isEdited else {
                if phase == .testing { phase = .idle }
                return
            }
            phase = result
            if case .worked = result, case .failed = appState.modelStatus { appState.remoteRevision += 1 }
        }
    }

    private func refreshSavedKey() {
        guard let host else {
            hasSavedKey = false
            return
        }
        do {
            hasSavedKey = try keys.hasKey(for: host)
        } catch {
            hasSavedKey = false
            fail("Reading the keychain", error)
        }
    }

    private func fail(_ action: String, _ error: any Error) {
        Self.log.error("\(action, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        phase = .failed(error.localizedDescription)
    }

    private static func host(of address: String) -> String? {
        (try? RemoteEndpoint.validated(address)).map(RemoteEndpoint.hostKey(of:))
    }
}

struct ServerPreset: Identifiable {
    let name: String
    let api: RemoteAPI
    let address: String

    var id: String { name }

    static let all = [
        ServerPreset(name: "OpenAI", api: .openAIChat, address: RemoteAPI.openAIChat.defaultBaseURL),
        ServerPreset(name: "Anthropic", api: .anthropic, address: RemoteAPI.anthropic.defaultBaseURL),
        ServerPreset(name: "OpenRouter", api: .openAIChat, address: "https://openrouter.ai/api/v1"),
        ServerPreset(name: "Ollama on this Mac", api: .openAIChat, address: "http://localhost:11434/v1"),
        ServerPreset(name: "LM Studio on this Mac", api: .openAIChat, address: "http://localhost:1234/v1"),
        ServerPreset(name: "llama.cpp server on this Mac", api: .openAICompletions, address: "http://localhost:8080/v1"),
    ]
}
