//
//  AISettingsPane.swift
//  Safari+
//

import SafariPlusCore
import SwiftUI

struct AISettingsPane: View {
    @ObservedObject var store = AIStore.shared

    var body: some View {
        SettingsPaneLayout {
            SettingsRow("ChatGPT") {
                ProviderSection(store: store, kind: .chatGPT)
            }

            SettingsDivider()

            SettingsRow("Claude") {
                Picker(selection: Binding(get: { store.claudeAccess }, set: { store.setClaudeAccess($0) })) {
                    Text("Claude Subscription").tag(ClaudeAccess.subscription)
                    Text("API Key").tag(ClaudeAccess.apiKey)
                } label: {
                    EmptyView()
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                ProviderSection(store: store, kind: .claude)
            }

            SettingsDivider()

            ForEach(AIFeature.allCases) { feature in
                SettingsRow(feature.title) {
                    Picker(selection: Binding(
                        get: { store.assignments[feature] },
                        set: { store.assign($0, to: feature) }
                    )) {
                        Text("Automatic").tag(AIProviderKind?.none)
                        ForEach(AIProviderKind.allCases) { kind in
                            Text(kind.title).tag(AIProviderKind?.some(kind))
                        }
                    } label: {
                        EmptyView()
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            SettingsNote("Safari+ runs OpenAI’s Codex and Anthropic’s Claude Code, signed in with your own account; the sign-in stays with them, in ~/.codex and ~/.claude. Page text goes only to the provider you choose. The page assistant opens from the Safari+ button in Safari (Ask AI) or with View › Assistant.")
        }
        .task { await store.refresh() }
    }
}

private struct ProviderSection: View {
    @ObservedObject var store: AIStore
    let kind: AIProviderKind
    @State private var key = ""
    @State private var testReply: String?
    @State private var isTesting = false

    private var usesKey: Bool { kind == .claude && store.claudeAccess == .apiKey }
    private var status: AIAccountStatus? { store.status[kind] }
    private var isWorking: Bool { store.working.contains(kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if usesKey {
                HStack(spacing: 6) {
                    SecureField(store.hasClaudeKey ? "Saved in Keychain" : "sk-ant-…", text: $key)
                        .frame(width: 260)
                    Button("Save Key") {
                        store.setClaudeKey(key)
                        key = ""
                    }
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    if store.hasClaudeKey {
                        Button("Remove") { store.setClaudeKey("") }
                    }
                }
                SettingsNote("Get a key at console.anthropic.com › API Keys. Use is billed to that account, not to a Claude subscription.")
            } else {
                account
            }

            if usesKey || status?.signedIn == true {
                modelPickers
            }

            if let message = store.messages[kind] ?? testReply {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var account: some View {
        HStack(spacing: 8) {
            Image(systemName: status?.signedIn == true ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(status?.signedIn == true ? .green : .secondary)
            Text(accountLine)
                .foregroundStyle(status?.signedIn == true ? .primary : .secondary)
            if isWorking || (store.isRefreshing && status == nil) { ProgressView().controlSize(.small) }
        }
        HStack(spacing: 6) {
            if status?.signedIn == true {
                Button("Sign Out") { store.signOut(kind) }
                    .disabled(isWorking)
            } else {
                Button(kind == .chatGPT ? "Sign In with ChatGPT…" : "Sign In with Claude…") { store.signIn(kind) }
                    .disabled(isWorking || status?.installed == false)
            }
            Button("Check Again") { Task { await store.refresh() } }
                .disabled(store.isRefreshing)
        }
        if status?.installed == false, let message = status?.message {
            SettingsNote(Text(message))
        }
    }

    private var accountLine: String {
        guard let status else { return String(localized: "Checking…") }
        guard status.installed else { return String(localized: "\(status.program.programName) is not installed") }
        guard status.signedIn else { return String(localized: "Not signed in") }
        let plan = status.plan.map { " · \($0.capitalized)" } ?? ""
        if let account = status.account, !account.isEmpty { return String(localized: "Signed in as \(account)") + plan }
        return String(localized: "Signed in") + plan
    }

    @ViewBuilder
    private var modelPickers: some View {
        let chosen = store.settings(for: kind)
        let models = store.models[kind] ?? []
        let efforts = models.first { $0.id == chosen.model }?.efforts
            ?? (kind == .claude ? ["low", "medium", "high", "xhigh", "max"] : ["low", "medium", "high"])
        HStack(spacing: 12) {
            Picker("Model:", selection: Binding(get: { chosen.model }, set: { store.setModel($0, for: kind) })) {
                Text("Default").tag("")
                ForEach(models) { model in
                    Text(model.name).tag(model.id)
                }
                if !chosen.model.isEmpty, !models.contains(where: { $0.id == chosen.model }) {
                    Text(chosen.model).tag(chosen.model)
                }
            }
            .fixedSize()
            Picker("Effort:", selection: Binding(get: { chosen.effort }, set: { store.setEffort($0, for: kind) })) {
                Text("Default").tag("")
                ForEach(efforts, id: \.self) { effort in
                    Text(effort.capitalized).tag(effort)
                }
            }
            .fixedSize()
            Button("Test") { test() }
                .disabled(isTesting)
            if isTesting { ProgressView().controlSize(.small) }
        }
    }

    private func test() {
        isTesting = true
        store.messages[kind] = nil
        testReply = String(localized: "Asking the model…")
        Task {
            var reply = ""
            do {
                let request = AIRequest(system: "Answer in one short sentence.",
                                        messages: [AIChatMessage(role: .user, text: "Say hello and name the model you are.")])
                for try await fragment in store.client(for: kind).stream(request) {
                    reply += fragment
                    testReply = reply
                }
                if reply.isEmpty { testReply = String(localized: "The model answered with no text.") }
            } catch {
                testReply = error.localizedDescription
            }
            isTesting = false
        }
    }
}
