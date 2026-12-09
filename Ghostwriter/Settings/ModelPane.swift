import Inference
import SwiftUI

struct ModelPane: View {
    @Environment(ModelLibrary.self) private var library
    @Environment(AppState.self) private var appState
    @Environment(Preferences.self) private var preferences
    @Environment(\.settingsMatches) private var matches
    @State private var pendingDeletion: ModelSpec?
    @State private var isConfirmingDeletion = false
    @State private var deletionError: String?
    @State private var isShowingDeletionError = false
    @State private var useError: String?
    @State private var isShowingUseError = false
    /// The source shown below the switch. Local model applies at once; Server waits for Apply in its section, so no
    /// text goes to a server before its settings are complete.
    @State private var source: ModelSource = .local
    /// Whether a search may show the source its matches are in. Off once the user picks a source during that search.
    @State private var followsSearch = true

    var body: some View {
        SettingsPaneView(pane: .model) {
            Section {
                ModelInUseRow(model: library.activeModel, status: appState.modelStatus, usesServer: preferences.modelSource == .server)
                SettingRow(ModelSetting.source) {
                    Picker(ModelSetting.source.text.title, selection: sourceChoice) {
                        ForEach(ModelSource.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            } footer: {
                if shownSource == .server, preferences.modelSource == .local {
                    Text("The local model stays in use until you click Apply below.")
                }
            }

            if shownSource == .local {
                localModelSections
            } else {
                ServerSection()
            }
        }
        .onAppear {
            source = preferences.modelSource
            library.refresh()
        }
        .onChange(of: preferences.modelSource) { source = preferences.modelSource }
        .onChange(of: matches) {
            followsSearch = true
            source = shownSource
        }
        .confirmationDialog(
            "Delete \(pendingDeletion?.displayName ?? "this model")?",
            isPresented: $isConfirmingDeletion,
            presenting: pendingDeletion
        ) { spec in
            Button("Delete", role: .destructive) { delete(spec) }
        } message: { spec in
            Text("This frees \(spec.sizeBytes.formatted(.byteCount(style: .file))). You can download it again later.")
        }
        .alert("Couldn\u{2019}t delete the model", isPresented: $isShowingDeletionError) {
            Button("OK") {}
        } message: {
            Text(deletionError ?? "")
        }
        .alert("Couldn\u{2019}t use the model", isPresented: $isShowingUseError) {
            Button("OK") {}
        } message: {
            Text(useError ?? "")
        }
    }

    /// A search shows the source of its first match in the same pass, so the page can scroll to that row. It never
    /// changes the source in use.
    private var shownSource: ModelSource {
        guard followsSearch, let found = matches.lazy.compactMap(ModelSetting.sourceOfRow(titled:)).first else { return source }
        return found
    }

    /// Choosing the local model applies at once: it sends nothing anywhere.
    private var sourceChoice: Binding<ModelSource> {
        Binding {
            shownSource
        } set: { choice in
            followsSearch = false
            source = choice
            if choice == .local { preferences.modelSource = .local }
        }
    }

    /// The current Ghostwriter setup: a model file on this Mac.
    @ViewBuilder private var localModelSections: some View {
        Section {
            if library.models.isEmpty {
                Text("No models are available yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(library.models) { spec in
                ModelRow(spec: spec) {
                    pendingDeletion = spec
                    isConfirmingDeletion = true
                }
            }
        } header: {
            Text("Models")
                .settingsSearchTarget(ModelSetting.models)
        } footer: {
            HardwareSummary(hardware: library.hardware)
        }

        if !library.foundModels.isEmpty {
            Section {
                ForEach(library.foundModels) { found in
                    FoundModelRow(found: found) { use(found) }
                }
            } header: {
                Text("Found on this Mac")
                    .settingsSearchTarget(ModelSetting.found)
            }
        }

        Section {
            SettingRow(ModelSetting.ownModels) {
                HStack {
                    Button("Show Folder", action: library.revealModelsFolder)
                    Button("Refresh", action: library.refresh)
                }
            }
        }
    }

    private func use(_ found: FoundModel) {
        do {
            try library.use(found)
        } catch {
            useError = error.localizedDescription
            isShowingUseError = true
        }
    }

    private func delete(_ spec: ModelSpec) {
        do {
            try library.delete(spec)
        } catch {
            deletionError = error.localizedDescription
            isShowingDeletionError = true
        }
    }
}

private struct ModelRow: View {
    @Environment(ModelLibrary.self) private var library
    let spec: ModelSpec
    let requestDeletion: () -> Void

    var body: some View {
        let installed = library.isInstalled(spec)
        let isActive = library.activeModel?.id == spec.id
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button {
                library.select(spec)
            } label: {
                Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(!installed)
            .help(installed ? "Use this model" : "Download the model first")
            .accessibilityLabel(isActive ? "\(spec.displayName), in use" : "Use \(spec.displayName)")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(spec.displayName).fontWeight(.medium)
                    if library.isRecommended(spec) {
                        Text("Recommended for your Mac")
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.tint.opacity(0.15), in: .rect(cornerRadius: 4))
                            .foregroundStyle(.tint)
                    }
                }
                if !spec.summary.isEmpty {
                    Text(spec.summary)
                        .font(.callout)
                }
                Text(details(installed: installed))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if library.mayExceedMemory(spec) {
                    Label("May not fit in this Mac\u{2019}s \(library.hardware.memoryGB) GB of memory alongside your apps.", systemImage: "memorychip")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let error = library.downloadErrors[spec.id] {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Spacer()
            ModelRowAction(spec: spec, installed: installed, requestDeletion: requestDeletion)
        }
        .padding(.vertical, 2)
    }

    private func details(installed: Bool) -> String {
        var parts = [spec.sizeBytes.formatted(.byteCount(style: .file))]
        if spec.minMemoryGB > 0 { parts.append("needs \(spec.minMemoryGB) GB memory") }
        if spec.family == .custom { parts.append("custom") }
        if installed { parts.append("downloaded") }
        return parts.joined(separator: " \u{00B7} ")
    }
}

private struct FoundModelRow: View {
    @Environment(ModelLibrary.self) private var library
    let found: FoundModel
    let use: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(found.displayName).fontWeight(.medium)
                Text(found.sizeAndSource)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if library.mayExceedMemory(bytes: found.sizeBytes) {
                    Label("May not fit in this Mac\u{2019}s \(library.hardware.memoryGB) GB of memory alongside your apps.", systemImage: "memorychip")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button("Use", action: use)
        }
        .padding(.vertical, 2)
    }
}

private struct ModelRowAction: View {
    @Environment(ModelLibrary.self) private var library
    let spec: ModelSpec
    let installed: Bool
    let requestDeletion: () -> Void

    var body: some View {
        if let progress = library.downloadProgress[spec.id] {
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .frame(width: 90)
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Cancel Download", systemImage: "xmark.circle.fill") { library.cancelDownload(spec) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        } else if installed {
            Button("Delete", systemImage: "trash", role: .destructive, action: requestDeletion)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Delete this model")
        } else {
            Button("Download") { library.download(spec) }
        }
    }
}

private struct HardwareSummary: View {
    let hardware: HardwareProfile

    var body: some View {
        Text("This Mac: \(hardware.chip.isEmpty ? "Apple silicon" : hardware.chip), \(hardware.memoryGB) GB memory.")
    }
}

private struct ModelInUseRow: View {
    let model: ModelSpec?
    let status: ModelStatus
    let usesServer: Bool

    var body: some View {
        LabeledContent {
            switch status {
            case .ready:
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .loading:
                ProgressView()
                    .controlSize(.small)
            case .downloading(let progress):
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            case .failed:
                Label("Failed", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            case .notInstalled, .unloadedWhileOff:
                EmptyView()
            }
        } label: {
            Text(title)
            Text(detail)
        }
        .settingsSearchTarget(ModelSetting.modelInUse)
    }

    private var title: String {
        guard usesServer else { return model?.displayName ?? "No model in use" }
        if case .ready(let name) = status { return name }
        return "Server"
    }

    private var detail: String {
        if usesServer, case .ready = status { return "Writing your suggestions on the server." }
        if usesServer, case .failed(let message) = status { return message }
        if usesServer, case .unloadedWhileOff = status { return "Paused while suggestions are off everywhere." }
        return switch status {
        case .notInstalled: "Download a model below to start getting suggestions."
        case .downloading: "Downloading the model\u{2026}"
        case .loading: "Loading the model\u{2026}"
        case .unloadedWhileOff: "Unloaded while suggestions are off everywhere."
        case .ready: model.map { $0.summary.isEmpty ? "Writing your suggestions." : $0.summary } ?? "Writing your suggestions."
        case .failed(let message): "The model failed to load: \(message)"
        }
    }
}

enum ModelSetting: SettingKey {
    case modelInUse, source, models, found, ownModels, apiType, server, apiModel, apiKey

    /// The source whose section holds the row, or nil for a row shown with both.
    static func sourceOfRow(titled title: String) -> ModelSource? {
        switch allCases.first(where: { $0.text.title == title }) {
        case .models, .found, .ownModels: .local
        case .apiType, .server, .apiModel, .apiKey: .server
        case .modelInUse, .source, nil: nil
        }
    }

    var text: SettingText {
        switch self {
        case .modelInUse: SettingText("Model in use", keywords: ["status", "loading", "ready", "failed"])
        case .source: SettingText("Suggestions come from", keywords: ["local", "server", "api", "openai", "anthropic", "claude", "ollama", "lm studio", "cloud"])
        case .apiType: SettingText("API", keywords: ["format", "openai", "anthropic", "chat", "completions"])
        case .server: SettingText("Server address", keywords: ["url", "base url", "endpoint", "localhost"])
        case .apiModel: SettingText("Model name", keywords: ["api", "gpt", "claude"])
        case .apiKey: SettingText("API key", keywords: ["key", "token", "keychain", "secret"])
        case .models: SettingText("Models", keywords: ["download", "gemma", "gguf", "delete"])
        case .found: SettingText("Found on this Mac", keywords: ["lm studio", "ollama", "hugging face", "llama.cpp", "gguf"])
        case .ownModels: SettingText("Your own models", subtitle: "Drop a base (pretrained, not instruct or chat) .gguf file into the Models folder, then refresh. Ghostwriter continues text, so base models work best.", keywords: ["gguf", "custom", "folder"])
        }
    }
}
