import Foundation
import GWCore
import Inference
import Prompting
import os

final class ModelController {
    nonisolated private static let log = Logger.gw("ModelController")

    private(set) var builder: PromptBuilder?
    /// Writes suggestions and drafts: the model on this Mac, or the API chosen in Settings > Model.
    private(set) var generator: any TextGenerator
    var onReady: (() -> Void)?

    /// Typo checks and proofreading score text with the model on this Mac, which an API cannot do.
    var isRemote: Bool { preferences.remoteAPI != nil }

    private let services: AppServices
    private let appState: AppState
    private let preferences: Preferences
    private let power: PowerMonitor
    private var loadedID: String?
    private var loadTask: Task<Void, Never>?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var memoryIsCritical = false
    private var usesRemote = false

    init(services: AppServices, appState: AppState, preferences: Preferences, power: PowerMonitor) {
        self.services = services
        self.appState = appState
        self.preferences = preferences
        self.power = power
        generator = services.engine
    }

    func start() {
        services.models.onActiveModelChange = { [weak self] _ in self?.reconcile() }
        services.remote.onPersistentFailure { [weak self] error, endpoint in
            Task { @MainActor in self?.remoteFailed(error, endpoint: endpoint) }
        }
        watchMemoryPressure()
        followBatteryPreference()
        followSuggestionSwitch()
        followRemoteSettings()
        reconcile()
    }

    private func followRemoteSettings() {
        withObservationTracking {
            _ = preferences.remoteAPI
            _ = preferences.remoteBaseURL
            _ = preferences.remoteModel
            _ = appState.remoteRevision
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.reconcile()
                self?.followRemoteSettings()
            }
        }
    }

    private var suggestionsOn: Bool {
        SuggestionSwitch(preferences: preferences, appState: appState, appRules: services.appRules).isOnEverywhere
    }

    private func followSuggestionSwitch() {
        withObservationTracking {
            _ = suggestionsOn
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.reconcile()
                self?.followSuggestionSwitch()
            }
        }
    }

    private func followBatteryPreference() {
        withObservationTracking {
            _ = preferences.batterySmallerModel
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.reconcile()
                self?.followBatteryPreference()
            }
        }
    }

    private func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.memoryIsCritical = source.data.contains(.critical)
                Self.log.info("Memory pressure \(self.memoryIsCritical ? "critical" : "normal", privacy: .public)")
                self.reconcile()
            }
        }
        source.resume()
        memoryPressure = source
    }

    func reconcile() {
        if let api = preferences.remoteAPI {
            usesRemote = true
            useRemote(api)
            return
        }
        if usesRemote {
            usesRemote = false
            services.remote.configure(nil)
            generator = services.engine
            builder = nil
            loadedID = nil
            appState.modelStatus = .notInstalled
        }
        let choice = ModelChoice.choose(
            active: services.models.activeModel,
            installed: services.models.models.filter(services.models.isInstalled),
            suggestionsOn: suggestionsOn,
            memoryIsCritical: memoryIsCritical,
            prefersSmallest: power.isOnBattery && preferences.batterySmallerModel
        )
        switch choice {
        case .unloadWhileOff:
            appState.modelStatus = .unloadedWhileOff
        case .unloadForMemory:
            appState.modelStatus = .failed(message: "Unloaded while memory is low. It reloads when memory frees up.")
        case .load, .noModel:
            break
        }
        let wanted = choice.model
        guard wanted?.id != loadedID else { return }
        let previous = loadTask
        previous?.cancel()
        builder = nil
        loadedID = wanted?.id
        guard let wanted else {
            loadTask = Task { [engine = services.engine] in
                await previous?.value
                await engine.unload()
            }
            return
        }
        appState.modelStatus = .loading
        loadTask = Task { [weak self, engine = services.engine] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let info = try await engine.load(modelAt: wanted.localURL, config: EngineConfig())
                guard !Task.isCancelled, let self else { return }
                if let tokenizer = engine.tokenizer {
                    self.builder = PromptBuilder(counter: tokenizer)
                }
                self.appState.modelStatus = .ready(name: wanted.displayName)
                Self.log.info("Loaded \(info.name, privacy: .public)")
                await engine.warmUp()
                guard !Task.isCancelled else { return }
                self.onReady?()
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loadedID = nil
                self.appState.modelStatus = .failed(message: error.localizedDescription)
                Self.log.error("Loading \(wanted.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Unloads the model on this Mac and sends suggestions to the API. The key is read from the keychain for the
    /// server's host only, so a key saved for one server never goes to another.
    private func useRemote(_ api: RemoteAPI) {
        let endpoint: RemoteEndpoint
        do {
            let host = RemoteEndpoint.hostKey(of: try RemoteEndpoint.validated(preferences.remoteBaseURL))
            let key = try services.apiKeys.key(for: host) ?? ""
            endpoint = try RemoteEndpoint(api: api, baseURL: preferences.remoteBaseURL, model: preferences.remoteModel, apiKey: key)
            // Choosing a source or preset applies it at once. Without this, the first suggestion would send the
            // user's text to a cloud server that can only refuse it.
            guard !key.isEmpty || endpoint.isOnThisMac else { throw RemoteError.missingKey }
        } catch {
            services.remote.configure(nil)
            loadedID = nil
            appState.modelStatus = .failed(message: error.localizedDescription)
            Self.log.error("The API settings are not usable: \(error.localizedDescription, privacy: .public)")
            return
        }
        let id = "remote \(api.rawValue) \(endpoint.url.absoluteString) \(endpoint.model) \(appState.remoteRevision)"
        guard id != loadedID else { return }
        loadedID = id
        loadTask?.cancel()
        let previous = loadTask
        loadTask = Task { [engine = services.engine] in
            await previous?.value
            await engine.unload()
        }
        services.remote.configure(endpoint)
        generator = services.remote
        builder = PromptBuilder(counter: ApproximateTokenCounter())
        appState.modelStatus = .ready(name: "\(endpoint.model) at \(endpoint.host)")
        Self.log.info("Using the API at \(endpoint.host, privacy: .public)")
        onReady?()
    }

    /// A failure for settings that have changed since the request was sent says nothing about the new ones.
    private func remoteFailed(_ error: RemoteError, endpoint: RemoteEndpoint) {
        guard isRemote, services.remote.endpoint == endpoint else { return }
        loadedID = nil
        appState.modelStatus = .failed(message: error.localizedDescription)
    }
}
