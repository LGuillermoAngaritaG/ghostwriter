import Inference
import SwiftUI

/// Where suggestions come from: the model on this Mac, or a model behind an API (OpenAI, Anthropic, or a server
/// such as Ollama, LM Studio or llama.cpp). Address and model apply together with the key, from Apply.
struct APISection: View {
    @Environment(Preferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(AppState.self) private var appState

    @State private var address = ""
    @State private var model = ""
    @State private var key = ""
    @State private var hasSavedKey = false
    @State private var message: (text: String, isError: Bool)?
    @State private var isChecking = false

    var body: some View {
        Section {
            SettingRow(ModelSetting.source) {
                Picker(ModelSetting.source.text.title, selection: source) {
                    Text("The model on this Mac").tag(RemoteAPI?.none)
                    Text("OpenAI or a compatible server (chat)").tag(RemoteAPI?.some(.openAIChat))
                    Text("A server that continues text (completions)").tag(RemoteAPI?.some(.openAICompletions))
                    Text("Anthropic").tag(RemoteAPI?.some(.anthropic))
                }
                .frame(width: 300)
            }
            if preferences.remoteAPI != nil {
                SettingRow(ModelSetting.server) {
                    HStack {
                        TextField("Server address", text: $address, prompt: Text(RemoteAPI.openAIChat.defaultBaseURL))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                        Menu("Presets") {
                            ForEach(Preset.all) { preset in
                                Button(preset.name) { apply(preset) }
                            }
                        }
                        .fixedSize()
                    }
                }
                SettingRow(ModelSetting.apiModel) {
                    TextField("Model", text: $model, prompt: Text(modelPrompt))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                }
                SettingRow(ModelSetting.apiKey, subtitle: keySubtitle) {
                    HStack {
                        SecureField("API key", text: $key, prompt: Text(hasSavedKey ? "Saved in the keychain" : "Paste the key"))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 200)
                        if hasSavedKey {
                            Button("Remove", role: .destructive, action: removeKey)
                        }
                    }
                }
                HStack {
                    if let message {
                        Label(message.text, systemImage: message.isError ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(message.isError ? .red : .green)
                            .font(.callout)
                            .lineLimit(3)
                    }
                    Spacer()
                    if isChecking { ProgressView().controlSize(.small) }
                    Button("Test", action: check)
                        .disabled(isChecking || isEdited)
                        .help(isEdited ? "Apply the changes first" : "Ask the server for a short suggestion")
                    Button("Apply", action: applyChanges)
                        .disabled(!isEdited)
                }
            }
        } header: {
            Text("Source")
        } footer: {
            if preferences.remoteAPI != nil {
                Text("""
                    The text you type and the context Ghostwriter reads (window text, copied text, your earlier \
                    writing) are sent to this server with each suggestion. Plain HTTP is allowed only for a server on \
                    this Mac. Terminals are left out unless you turn suggestions on for them in Apps. Typo fixes then come from \
                    the spell checker alone, and proofreading needs Apple Intelligence.
                    """)
            }
        }
        .onAppear(perform: load)
        .onChange(of: preferences.remoteAPI) { load() }
        .onChange(of: address) { refreshSavedKey() }
    }

    private var source: Binding<RemoteAPI?> {
        Binding {
            preferences.remoteAPI
        } set: { api in
            let defaults = RemoteAPI.allCases.map(\.defaultBaseURL)
            if let api, preferences.remoteBaseURL.isEmpty || defaults.contains(preferences.remoteBaseURL) {
                preferences.remoteBaseURL = api.defaultBaseURL
            }
            preferences.remoteAPI = api
        }
    }

    private var modelPrompt: String {
        switch preferences.remoteAPI {
        case .anthropic: "claude-opus-5-5"
        case .openAICompletions: "the model the server loaded"
        case .openAIChat, nil: "for example gpt-5.6-terra or llama3.2"
        }
    }

    private var keySubtitle: String {
        "Stored in your login keychain for \(hostOfAddress ?? "this server") only, never in the preferences file. Leave it empty for a server on this Mac that needs none."
    }

    private var hostOfAddress: String? {
        (try? RemoteEndpoint.validated(address)).map(RemoteEndpoint.hostKey(of:))
    }

    private var isEdited: Bool {
        address != preferences.remoteBaseURL || model != preferences.remoteModel || !key.isEmpty
    }

    private func load() {
        address = preferences.remoteBaseURL
        model = preferences.remoteModel
        key = ""
        message = nil
        refreshSavedKey()
    }

    private func refreshSavedKey() {
        guard let host = hostOfAddress else {
            hasSavedKey = false
            return
        }
        do {
            hasSavedKey = try services.apiKeys.key(for: host) != nil
        } catch {
            hasSavedKey = false
            message = (error.localizedDescription, true)
        }
    }

    private func apply(_ preset: Preset) {
        preferences.remoteBaseURL = preset.address
        preferences.remoteAPI = preset.api
        load()
    }

    private func applyChanges() {
        let host: String
        do {
            host = RemoteEndpoint.hostKey(of: try RemoteEndpoint.validated(address))
        } catch {
            message = (error.localizedDescription, true)
            return
        }
        if !key.isEmpty {
            do {
                try services.apiKeys.save(key, for: host)
            } catch {
                message = (error.localizedDescription, true)
                return
            }
            key = ""
            appState.remoteRevision += 1
        }
        preferences.remoteBaseURL = address.trimmingCharacters(in: .whitespacesAndNewlines)
        preferences.remoteModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        address = preferences.remoteBaseURL
        model = preferences.remoteModel
        refreshSavedKey()
        message = nil
    }

    private func removeKey() {
        guard let host = hostOfAddress else { return }
        do {
            try services.apiKeys.delete(for: host)
            appState.remoteRevision += 1
            message = nil
        } catch {
            message = (error.localizedDescription, true)
        }
        refreshSavedKey()
    }

    /// A test that works after a failure puts the API back in use.
    private func check() {
        guard services.remote.endpoint != nil else {
            if case .failed(let reason) = appState.modelStatus { message = (reason, true) }
            return
        }
        isChecking = true
        message = nil
        Task {
            defer { isChecking = false }
            do {
                let text = try await services.remote.check()
                message = text.isEmpty ? ("The server answered without a suggestion.", true) : ("Works: \u{201C}\(text)\u{201D}", false)
                if case .failed = appState.modelStatus { appState.remoteRevision += 1 }
            } catch {
                message = (error.localizedDescription, true)
            }
        }
    }
}

private struct Preset: Identifiable {
    let name: String
    let api: RemoteAPI
    let address: String

    var id: String { name }

    static let all = [
        Preset(name: "OpenAI", api: .openAIChat, address: RemoteAPI.openAIChat.defaultBaseURL),
        Preset(name: "Anthropic", api: .anthropic, address: RemoteAPI.anthropic.defaultBaseURL),
        Preset(name: "OpenRouter", api: .openAIChat, address: "https://openrouter.ai/api/v1"),
        Preset(name: "Ollama on this Mac", api: .openAIChat, address: "http://localhost:11434/v1"),
        Preset(name: "LM Studio on this Mac", api: .openAIChat, address: "http://localhost:1234/v1"),
        Preset(name: "llama.cpp server on this Mac", api: .openAICompletions, address: "http://localhost:8080/v1"),
    ]
}
