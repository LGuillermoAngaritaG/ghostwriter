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
    var isRemote: Bool { preferences.modelSource == .server }

    private let services: AppServices
    private let appState: AppState
    private let preferences: Preferences
    private let power: PowerMonitor
    private var loadedID: String?
    private var loadTask: Task<Void, Never>?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var memoryIsCritical = false
    private var usesRemote = false
    /// Counts the server engines made, so a failure from an older engine is ignored even when its settings return.
    private var remoteActivation = 0
    private var remoteRetry: Task<Void, Never>?

    init(services: AppServices, appState: AppState, preferences: Preferences, power: PowerMonitor) {
        self.services = services
        self.appState = appState
        self.preferences = preferences
        self.power = power
        generator = services.engine
    }

    func start() {
        services.models.onActiveModelChange = { [weak self] _ in self?.reconcile() }
        watchMemoryPressure()
        followBatteryPreference()
        followSuggestionSwitch()
        followRemoteSettings()
        reconcile()
    }

    private func followRemoteSettings() {
        withObservationTracking {
            _ = preferences.modelSource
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
        if isRemote {
            usesRemote = true
            if suggestionsOn {
                useRemote(preferences.remoteAPI)
            } else {
                // Nothing goes to the server while suggestions are off everywhere.
                if loadedID != nil {
                    loadedID = nil
                    stopRemote()
                    unloadLocalModel()
                }
                appState.modelStatus = .unloadedWhileOff
            }
            return
        }
        if usesRemote {
            usesRemote = false
            stopRemote()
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
            let key = try services.server.keys.key(for: host) ?? ""
            endpoint = try RemoteEndpoint(api: api, baseURL: preferences.remoteBaseURL, model: preferences.remoteModel, apiKey: key)
            guard endpoint.mayReceiveText else { throw RemoteError.missingKey }
        } catch {
            let id = "invalid \(error.localizedDescription) \(appState.remoteRevision)"
            guard id != loadedID else { return }
            loadedID = id
            stopRemote()
            unloadLocalModel()
            appState.modelStatus = .failed(message: error.localizedDescription)
            Self.log.error("The API settings are not usable: \(error.localizedDescription, privacy: .public)")
            return
        }
        let id = "remote \(api.rawValue) \(endpoint.url.absoluteString) \(endpoint.model) \(appState.remoteRevision)"
        guard id != loadedID else { return }
        loadedID = id
        stopRemote()
        unloadLocalModel()
        let activation = remoteActivation
        let remote = RemoteEngine(endpoint: endpoint, session: services.server.session) { [weak self] error in
            Task { @MainActor in self?.remoteFailed(error, activation: activation) }
        }
        services.server.engine = remote
        generator = remote
        builder = PromptBuilder(counter: ApproximateTokenCounter())
        appState.modelStatus = .ready(name: "\(endpoint.model) at \(endpoint.host)")
        Self.log.info("Using the API at \(endpoint.host, privacy: .public)")
        onReady?()
    }

    private func stopRemote() {
        remoteActivation += 1
        remoteRetry?.cancel()
        remoteRetry = nil
        services.server.engine?.cancel()
        services.server.engine = nil
        generator = services.engine
        builder = nil
    }

    private func unloadLocalModel() {
        loadTask?.cancel()
        let previous = loadTask
        loadTask = Task { [engine = services.engine] in
            await previous?.value
            await engine.unload()
        }
    }

    /// A failure from an engine for older settings says nothing about the current ones. A failure the user must fix
    /// stays until the settings change or a test in Settings works. Other failures, such as a busy or stopped
    /// server, pause suggestions for a while and then try again.
    private func remoteFailed(_ error: RemoteError, activation: Int) {
        guard activation == remoteActivation, case .ready(let name) = appState.modelStatus else { return }
        guard !error.needsUser else {
            appState.modelStatus = .failed(message: error.localizedDescription)
            return
        }
        appState.modelStatus = .failed(message: "\(error.localizedDescription) Ghostwriter tries again in a minute.")
        remoteRetry?.cancel()
        remoteRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, !Task.isCancelled, activation == self.remoteActivation, case .failed = self.appState.modelStatus else { return }
            self.appState.modelStatus = .ready(name: name)
        }
    }
}
