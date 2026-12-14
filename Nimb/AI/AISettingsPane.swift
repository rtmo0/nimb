//
//  AISettingsPane.swift
//  Nimb
//
//  One provider answers everywhere (the chat and the Call Assistant): it is
//  picked from the list, connected, and checked with a real request.
//

import NimbCore
import SwiftUI

struct AISettingsPane: View {
    @ObservedObject var store = AIStore.shared

    var body: some View {
        SettingsPaneLayout {
            SettingsRow("Provider") {
                VStack(spacing: 4) {
                    ForEach(AIProviderKind.allCases) { kind in
                        ProviderRow(store: store, kind: kind)
                    }
                }
            }

            SettingsDivider()

            ProviderSetup(store: store, kind: store.activeProvider)
                .id(store.activeProvider)

            SettingsNote("Used by the chat and the Call Assistant. Page text and transcripts go only to this provider.")
        }
        .task { await store.refresh() }
    }
}

/// A provider in the list: its logo, name and whether it is connected.
private struct ProviderRow: View {
    @ObservedObject var store: AIStore
    let kind: AIProviderKind

    private var isActive: Bool { store.activeProvider == kind }

    var body: some View {
        Button { store.setActiveProvider(kind) } label: {
            HStack(spacing: 10) {
                Image(kind.logo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                Text(kind.title)
                    .font(.system(size: 13, weight: isActive ? .semibold : .regular))
                Spacer(minLength: 6)
                Text(stateLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.5))
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var stateLine: String {
        switch store.checks[kind] {
        case .passed: return String(localized: "Works")
        case .failed: return String(localized: "Check failed")
        default: break
        }
        if store.isReady(kind) { return String(localized: "Connected") }
        return store.usesKey(kind) ? String(localized: "No key") : String(localized: "Not signed in")
    }
}

/// Connecting the chosen provider: sign-in or key, model, effort and Check.
private struct ProviderSetup: View {
    @ObservedObject var store: AIStore
    let kind: AIProviderKind
    @State private var key = ""

    private var status: AIAccountStatus? { store.status[kind] }
    private var isWorking: Bool { store.working.contains(kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if kind == .claude {
                SettingsRow("Connection") {
                    Picker(selection: Binding(get: { store.claudeAccess }, set: { store.setClaudeAccess($0) })) {
                        Text("Claude Subscription").tag(ClaudeAccess.subscription)
                        Text("API Key").tag(ClaudeAccess.apiKey)
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }

            if store.usesKey(kind) {
                SettingsRow("API Key") { keyField }
            } else {
                SettingsRow("Account") { account }
            }

            if store.isReady(kind) {
                SettingsRow("Model") { modelPickers }
            }

            SettingsRow("Check") { checkRow }
        }
    }

    // MARK: Key

    private var keyField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SecureField(store.hasKey(kind) ? String(localized: "Saved in Keychain") : "sk-…", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
                Button("Save") {
                    store.setKey(key, for: kind)
                    key = ""
                    store.check(kind)
                }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                if store.hasKey(kind) {
                    Button("Remove") { store.setKey("", for: kind) }
                }
            }
            SettingsNote(kind == .deepSeek
                ? "Get a key at platform.deepseek.com › API Keys. Use is billed to that account."
                : "Get a key at console.anthropic.com › API Keys. Use is billed to that account, not to a Claude subscription.")
        }
    }

    // MARK: Subscription

    private var account: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: status?.signedIn == true ? "checkmark.circle.fill" : "circle.dashed")
                    .foregroundStyle(status?.signedIn == true ? .green : .secondary)
                Text(accountLine)
                    .foregroundStyle(status?.signedIn == true ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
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
                Button("Refresh") { Task { await store.refresh() } }
                    .disabled(store.isRefreshing)
            }
            if status?.installed == false, let message = status?.message {
                SettingsNote(Text(message))
            }
            if let message = store.messages[kind] {
                SettingsNote(Text(message))
            }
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

    // MARK: Model

    @ViewBuilder
    private var modelPickers: some View {
        let chosen = store.settings(for: kind)
        let models = store.models[kind] ?? []
        let efforts = store.efforts(for: kind)
        VStack(alignment: .leading, spacing: 8) {
            Picker("Model", selection: Binding(get: { chosen.model }, set: { store.setModel($0, for: kind) })) {
                Text("Default").tag("")
                ForEach(models) { model in
                    Text(model.name).tag(model.id)
                }
                if !chosen.model.isEmpty, !models.contains(where: { $0.id == chosen.model }) {
                    Text(chosen.model).tag(chosen.model)
                }
            }
            .labelsHidden()
            .fixedSize()
            if !efforts.isEmpty {
                Picker("Effort", selection: Binding(get: { chosen.effort }, set: { store.setEffort($0, for: kind) })) {
                    Text("Default effort").tag("")
                    ForEach(efforts, id: \.self) { effort in
                        Text(AssistantView.effortTitle(effort)).tag(effort)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    // MARK: Check

    private var checkRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    store.check(kind)
                } label: {
                    Label("Check Provider", systemImage: "checkmark.seal")
                }
                .disabled(store.checks[kind] == .running || !store.isReady(kind))
                if store.checks[kind] == .running { ProgressView().controlSize(.small) }
            }
            switch store.checks[kind] {
            case .passed(let reply):
                Label {
                    Text("Works. The model answered: \(reply)")
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.callout)
            case .failed(let message):
                Label {
                    Text(message)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.callout)
            case .running:
                Text("Sending a short test request…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case nil:
                SettingsNote(store.isReady(kind)
                    ? "Sends one short request to make sure answers come back."
                    : "Connect the provider first.")
            }
        }
    }
}
