import Inference
import SwiftUI

/// The settings of the Server source: a model behind an API (OpenAI, Anthropic, or a server such as Ollama, LM Studio
/// or llama.cpp). Nothing applies before Apply.
struct ServerSection: View {
    @Environment(AppServices.self) private var services
    @State private var isConfirmingKeyRemoval = false

    var body: some View {
        @Bindable var server = services.server
        Section {
            SettingRow(ModelSetting.apiType) {
                Picker(ModelSetting.apiType.text.title, selection: $server.api) {
                    ForEach(RemoteAPI.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .fixedSize()
            }
            SettingRow(ModelSetting.server) {
                HStack {
                    TextField(ModelSetting.server.text.title, text: $server.address, prompt: Text(server.api.defaultBaseURL))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                    Menu("Presets") {
                        ForEach(ServerPreset.all) { preset in
                            Button(preset.name) { server.use(preset) }
                        }
                    }
                    .fixedSize()
                }
            }
            SettingRow(ModelSetting.apiModel) {
                TextField(ModelSetting.apiModel.text.title, text: $server.model, prompt: Text(server.api.modelExample))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
            }
            SettingRow(ModelSetting.apiKey, subtitle: keySubtitle) {
                HStack {
                    SecureField(ModelSetting.apiKey.text.title, text: $server.key, prompt: Text(server.hasSavedKey ? "Saved in the keychain" : "Paste the key"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                    if server.hasSavedKey {
                        Button("Remove Key\u{2026}", role: .destructive) { isConfirmingKeyRemoval = true }
                    }
                }
            }
            HStack {
                switch server.phase {
                case .worked(let text):
                    Label(text, systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                        .font(.callout)
                        .lineLimit(3)
                case .failed(let text):
                    Label(text, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.callout)
                        .lineLimit(3)
                case .idle, .testing:
                    EmptyView()
                }
                Spacer()
                if server.phase == .testing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Testing the server")
                }
                Button("Test", action: server.test)
                    .disabled(server.phase == .testing || server.isEdited)
                    .help(server.isEdited ? "Apply the changes first" : "Ask the server for a short suggestion")
                Button("Apply", action: server.apply)
                    .disabled(!server.isEdited)
            }
        } header: {
            Text("Server")
        } footer: {
            Text("""
                The text you type and the context Ghostwriter reads (window text, copied text, and earlier writing \
                recorded in any app) are sent to this server with each suggestion. Plain HTTP is allowed only for a \
                server on this Mac. Terminals are left out unless you turn suggestions on for them in Apps. Typo \
                fixes then come from the spell checker alone, and proofreading needs Apple Intelligence.
                """)
        }
        .onAppear(perform: server.load)
        .confirmationDialog("Remove the API key for \(server.host ?? "this server")?", isPresented: $isConfirmingKeyRemoval) {
            Button("Remove Key", role: .destructive, action: server.removeKey)
        } message: {
            Text("The key is deleted from your login keychain. Suggestions from this server stop until you paste a key again.")
        }
    }

    private var keySubtitle: String {
        "Stored in your login keychain for \(services.server.host ?? "this server") only, never in the preferences file. Leave it empty for a server on this Mac that needs none."
    }
}

extension RemoteAPI {
    var title: String {
        switch self {
        case .openAIChat: "OpenAI or a compatible server (chat)"
        case .openAICompletions: "A server that continues text (completions)"
        case .anthropic: "Anthropic"
        }
    }

    fileprivate var modelExample: String {
        switch self {
        case .anthropic: "claude-opus-5-5"
        case .openAICompletions: "the model the server loaded"
        case .openAIChat: "for example gpt-5.6-terra or llama3.2"
        }
    }
}
