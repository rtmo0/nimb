//
//  AISettingsPane.swift
//  Safari+
//

import SwiftUI

struct AISettingsPane: View {
    @ObservedObject var store = AIStore.shared
    @State private var editing: AIProviderConfig?
    @State private var selection: UUID?

    var body: some View {
        SettingsPaneLayout {
            SettingsRow("Models") {
                providerList
                HStack(spacing: 6) {
                    Menu("Add") {
                        ForEach(AIProviderKind.allCases) { kind in
                            Button(kind.title) { editing = AIProviderConfig(kind: kind) }
                        }
                    }
                    .fixedSize()
                    Button("Edit…") { editing = selectedProvider }
                        .disabled(selectedProvider == nil)
                    Button("Remove") {
                        if let provider = selectedProvider { store.delete(provider) }
                        selection = nil
                    }
                    .disabled(selectedProvider == nil)
                }
                SettingsNote("Keys are kept in your Keychain. Page text goes only to the model you choose; local models and Apple Intelligence keep it on this Mac.")
            }

            SettingsDivider()

            ForEach(AIFeature.allCases) { feature in
                SettingsRow(feature.title) {
                    Picker(selection: Binding(
                        get: { store.assignments[feature] },
                        set: { store.assign($0, to: feature) }
                    )) {
                        Text("First in the List").tag(UUID?.none)
                        ForEach(store.providers) { provider in
                            Text(provider.displayName).tag(UUID?.some(provider.id))
                        }
                    } label: {
                        EmptyView()
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            SettingsNote("The page assistant opens from the Safari+ button in Safari (Ask AI) or with View › Assistant.")
        }
        .sheet(item: $editing) { provider in
            ProviderEditor(provider: provider, isNew: !store.providers.contains { $0.id == provider.id })
        }
    }

    private var selectedProvider: AIProviderConfig? {
        store.providers.first { $0.id == selection }
    }

    private var providerList: some View {
        List(selection: $selection) {
            ForEach(store.providers) { provider in
                HStack(spacing: 8) {
                    Image(systemName: provider.kind.isLocal ? "desktopcomputer" : "cloud")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(provider.name)
                        Text(provider.kind == .appleOnDevice ? provider.kind.title : provider.model)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if provider.kind.keyIsRequired && !store.hasKey(provider) {
                        Text("No key").font(.caption).foregroundStyle(.red)
                    }
                }
                .tag(provider.id)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { editing = provider }
            }
        }
        .listStyle(.bordered(alternatesRowBackgrounds: true))
        .frame(height: 130)
        .overlay {
            if store.providers.isEmpty {
                Text("No models yet. Use Add.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ProviderEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var provider: AIProviderConfig
    let isNew: Bool
    @State private var key = ""
    @State private var keyChanged = false
    @State private var models: [String] = []
    @State private var status: String?
    @State private var isWorking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "Add \(provider.kind.title)" : "Edit \(provider.name)")
                .font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Name:").gridColumnAlignment(.trailing)
                    TextField("Name", text: $provider.name).labelsHidden()
                }
                if provider.kind.usesBaseURL {
                    GridRow {
                        Text("Server:")
                        TextField("https://…/v1", text: $provider.baseURL).labelsHidden()
                    }
                }
                if provider.kind.usesKey {
                    GridRow {
                        Text("API key:")
                        SecureField(provider.kind.keyIsRequired ? "Required" : "Optional", text: $key)
                            .labelsHidden()
                            .onChange(of: key) { _, _ in keyChanged = true }
                    }
                }
                if provider.kind != .appleOnDevice {
                    GridRow {
                        Text("Model:")
                        HStack(spacing: 6) {
                            TextField("Model ID", text: $provider.model).labelsHidden()
                            Menu {
                                ForEach(models, id: \.self) { model in
                                    Button(model) { provider.model = model }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .disabled(models.isEmpty)
                            Button("Load List") { loadModels() }
                                .disabled(isWorking)
                        }
                    }
                }
            }

            if provider.kind == .anthropic {
                SettingsNote("Get a key at console.anthropic.com › API Keys. Claude Opus 5.5 is the default; Claude Sonnet 5.5 and Claude Haiku 5.5 are faster and cheaper.")
            } else if provider.kind == .ollama {
                SettingsNote("Start Ollama, then pull a model, for example: ollama pull qwen3")
            } else if provider.kind == .lmStudio {
                SettingsNote("In LM Studio, load a model and start the local server (Developer › Start Server).")
            } else if provider.kind == .appleOnDevice, let message = AppleOnDeviceClient.availabilityMessage {
                SettingsNote(Text(message))
            }

            if let status {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Test") { test() }.disabled(isWorking)
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    AIStore.shared.save(provider, key: keyChanged ? key : nil)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(provider.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if !isNew, provider.kind.usesKey { key = AIKeychain.get(provider.id) ?? "" }
            keyChanged = isNew
        }
    }

    /// A client built from the fields as they stand, before saving.
    private var draftClient: AIClient {
        switch provider.kind {
        case .anthropic: AnthropicClient(apiKey: key, model: provider.model)
        case .appleOnDevice: AppleOnDeviceClient()
        default: OpenAICompatibleClient(baseURL: provider.baseURL, apiKey: key, model: provider.model)
        }
    }

    private func loadModels() {
        isWorking = true
        status = nil
        Task {
            do {
                models = try await draftClient.listModels()
                status = models.isEmpty ? String(localized: "The server listed no models.") : String(localized: "\(models.count) models available.")
                if provider.model.isEmpty, let first = models.first { provider.model = first }
            } catch {
                status = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func test() {
        isWorking = true
        status = String(localized: "Asking the model…")
        Task {
            var reply = ""
            do {
                let request = AIRequest(system: "Answer in one short sentence.",
                                        messages: [AIChatMessage(role: .user, text: "Say hello and name yourself.")])
                for try await fragment in draftClient.stream(request) {
                    reply += fragment
                    status = reply
                }
                if reply.isEmpty { status = String(localized: "The model answered with no text.") }
            } catch {
                status = error.localizedDescription
            }
            isWorking = false
        }
    }
}
