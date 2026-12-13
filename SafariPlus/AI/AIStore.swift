//
//  AIStore.swift
//  Safari+
//
//  The AI layer's configuration. Two providers, each through a subscription
//  the user already has: ChatGPT (signed in with OpenAI's OAuth through
//  Codex) and Claude (signed in through Claude Code, or an Anthropic API
//  key kept in the Keychain). Which one each feature uses, and the model.
//

import Foundation
import SafariPlusCore
import Security
import SwiftUI

enum AIProviderKind: String, Codable, CaseIterable, Identifiable {
    case chatGPT
    case claude

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chatGPT: "ChatGPT"
        case .claude: "Claude"
        }
    }

    var program: AISubscriptionProgram {
        switch self {
        case .chatGPT: .codex
        case .claude: .claude
        }
    }

    var symbol: String {
        switch self {
        case .chatGPT: "bubble.left.and.text.bubble.right"
        case .claude: "sparkle"
        }
    }
}

/// How Claude is reached: the user's Claude subscription through Claude Code, or an API key.
enum ClaudeAccess: String, Codable, CaseIterable, Identifiable {
    case subscription
    case apiKey

    var id: String { rawValue }
}

struct AIProviderSettings: Codable, Equatable {
    /// Empty: the program's own default.
    var model = ""
    /// Empty: the model's own default.
    var effort = ""
}

/// Features that call a model; each can use its own provider.
enum AIFeature: String, Codable, CaseIterable, Identifiable {
    case pageAssistant
    case callAssistant

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .pageAssistant: "Page Assistant"
        case .callAssistant: "Call Assistant"
        }
    }
}

@MainActor
final class AIStore: ObservableObject {
    static let shared = AIStore()

    @Published private(set) var settings: [AIProviderKind: AIProviderSettings] = [:]
    @Published private(set) var claudeAccess: ClaudeAccess = .subscription
    @Published private(set) var assignments: [AIFeature: AIProviderKind] = [:]
    @Published private(set) var status: [AIProviderKind: AIAccountStatus] = [:]
    @Published private(set) var models: [AIProviderKind: [AIModelInfo]] = [:]
    @Published private(set) var working: Set<AIProviderKind> = []
    @Published private(set) var isRefreshing = false
    @Published var messages: [AIProviderKind: String] = [:]

    private let settingsKey = "ai.providerSettings"
    private let accessKey = "ai.claudeAccess"
    private let assignmentsKey = "ai.featureProviders"
    static let claudeKeyAccount = "claude-api-key"

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: settingsKey),
           let saved = try? JSONDecoder().decode([String: AIProviderSettings].self, from: data) {
            for (kind, value) in saved { if let kind = AIProviderKind(rawValue: kind) { settings[kind] = value } }
        }
        if let raw = defaults.string(forKey: accessKey), let access = ClaudeAccess(rawValue: raw) { claudeAccess = access }
        if let raw = defaults.dictionary(forKey: assignmentsKey) as? [String: String] {
            for (feature, kind) in raw {
                if let feature = AIFeature(rawValue: feature), let kind = AIProviderKind(rawValue: kind) { assignments[feature] = kind }
            }
        }
        // The first version kept a list of providers; it is gone. An Anthropic key in it carries over.
        if let data = defaults.data(forKey: "ai.providers"),
           let old = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            for provider in old {
                guard let id = provider["id"] as? String else { continue }
                if provider["kind"] as? String == "anthropic", AIKeychain.get(Self.claudeKeyAccount) == nil,
                   let key = AIKeychain.get(id), !key.isEmpty {
                    AIKeychain.set(key, for: Self.claudeKeyAccount)
                    claudeAccess = .apiKey
                }
                AIKeychain.delete(id)
            }
        }
        defaults.removeObject(forKey: "ai.providers")
        defaults.removeObject(forKey: "ai.assignments")
    }

    // MARK: Readiness

    func settings(for kind: AIProviderKind) -> AIProviderSettings { settings[kind] ?? AIProviderSettings() }

    var hasClaudeKey: Bool { AIKeychain.get(Self.claudeKeyAccount)?.isEmpty == false }

    /// Whether the provider can answer now, as far as is known.
    func isReady(_ kind: AIProviderKind) -> Bool {
        if kind == .claude, claudeAccess == .apiKey { return hasClaudeKey }
        return status[kind]?.signedIn == true
    }

    var readyProviders: [AIProviderKind] { AIProviderKind.allCases.filter(isReady) }

    /// The provider a feature uses: its own choice, else the first that is ready.
    func provider(for feature: AIFeature) -> AIProviderKind? {
        if let chosen = assignments[feature] { return chosen }
        return readyProviders.first ?? (status.isEmpty ? .chatGPT : nil)
    }

    func assign(_ kind: AIProviderKind?, to feature: AIFeature) {
        assignments[feature] = kind
        persist()
    }

    func client(for kind: AIProviderKind) -> AIClient {
        let chosen = settings(for: kind)
        let effort = chosen.effort.isEmpty ? nil : chosen.effort
        if kind == .claude, claudeAccess == .apiKey {
            return AnthropicClient(apiKey: AIKeychain.get(Self.claudeKeyAccount) ?? "", model: chosen.model, effort: effort)
        }
        return SubscriptionClient(program: kind.program, model: chosen.model, effort: effort)
    }

    func displayName(_ kind: AIProviderKind) -> String {
        let model = settings(for: kind).model
        let name = models[kind]?.first { $0.id == model }?.name ?? model
        return name.isEmpty ? kind.title : "\(kind.title) · \(name)"
    }

    // MARK: Changes

    func setModel(_ model: String, for kind: AIProviderKind) {
        var chosen = settings(for: kind)
        chosen.model = model
        // An effort the new model doesn't offer goes back to its default.
        if let offered = models[kind]?.first(where: { $0.id == model })?.efforts, !offered.contains(chosen.effort) { chosen.effort = "" }
        settings[kind] = chosen
        persist()
    }

    func setEffort(_ effort: String, for kind: AIProviderKind) {
        var chosen = settings(for: kind)
        chosen.effort = effort
        settings[kind] = chosen
        persist()
    }

    func setClaudeAccess(_ access: ClaudeAccess) {
        claudeAccess = access
        persist()
    }

    func setClaudeKey(_ key: String) {
        AIKeychain.set(key, for: Self.claudeKeyAccount)
        objectWillChange.send()
    }

    // MARK: Accounts

    /// Asks MediaService whether Codex and Claude Code are installed and signed in, and what models they offer.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        for item in await AIServiceClient.shared.status() {
            if let kind = AIProviderKind.allCases.first(where: { $0.program == item.program }) { status[kind] = item }
        }
        for kind in AIProviderKind.allCases where status[kind]?.installed == true {
            let list = await AIServiceClient.shared.models(kind.program)
            if !list.isEmpty { models[kind] = list }
        }
        if models[.claude] == nil { models[.claude] = AIServiceClient.claudeModelsFallback }
    }

    func signIn(_ kind: AIProviderKind) {
        guard !working.contains(kind) else { return }
        working.insert(kind)
        messages[kind] = String(localized: "Finish signing in in your browser…")
        Task {
            let error = await AIServiceClient.shared.signIn(kind.program)
            working.remove(kind)
            messages[kind] = error
            await refresh()
        }
    }

    func signOut(_ kind: AIProviderKind) {
        guard !working.contains(kind) else { return }
        working.insert(kind)
        Task {
            let error = await AIServiceClient.shared.signOut(kind.program)
            working.remove(kind)
            messages[kind] = error
            await refresh()
        }
    }

    private func persist() {
        let defaults = UserDefaults.standard
        let saved = Dictionary(uniqueKeysWithValues: settings.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: settingsKey) }
        defaults.set(claudeAccess.rawValue, forKey: accessKey)
        defaults.set(Dictionary(uniqueKeysWithValues: assignments.map { ($0.key.rawValue, $0.value.rawValue) }),
                     forKey: assignmentsKey)
    }
}

// MARK: - MediaService

/// The app's side of the AI calls MediaService answers: it runs Codex and Claude Code, which the sandboxed app cannot.
final class AIServiceClient: @unchecked Sendable {
    static let shared = AIServiceClient()

    /// Claude Code takes these names; used until the service has answered.
    static let claudeModelsFallback: [AIModelInfo] = ["opus", "sonnet", "haiku"].map {
        AIModelInfo(id: $0, name: $0.prefix(1).uppercased() + $0.dropFirst(), efforts: ["low", "medium", "high", "xhigh", "max"])
    }

    private let lock = NSLock()
    private var connection: NSXPCConnection?

    private func proxy(onError: @escaping () -> Void) -> MediaServiceProtocol? {
        let connection = lock.withLock { () -> NSXPCConnection in
            if let connection = self.connection { return connection }
            let made = NSXPCConnection(serviceName: MediaServiceName.value)
            made.remoteObjectInterface = NSXPCInterface(with: MediaServiceProtocol.self)
            made.invalidationHandler = { [weak self] in self?.lock.withLock { self?.connection = nil } }
            made.resume()
            self.connection = made
            return made
        }
        return connection.remoteObjectProxyWithErrorHandler { _ in onError() } as? MediaServiceProtocol
    }

    /// One call, answered once: by the service, or with `fallback` when the connection fails.
    private func call<Value>(_ fallback: Value, _ body: @escaping (MediaServiceProtocol, @escaping (Value) -> Void) -> Void) async -> Value {
        await withCheckedContinuation { continuation in
            let once = Once()
            guard let proxy = proxy(onError: { once.run { continuation.resume(returning: fallback) } }) else {
                continuation.resume(returning: fallback)
                return
            }
            body(proxy) { value in once.run { continuation.resume(returning: value) } }
        }
    }

    private static let unreachable = String(localized: "Safari+ could not reach its helper service.")

    func videoTranscript(_ pageURL: String) async -> VideoTranscript {
        let data = await call(Data()) { proxy, reply in proxy.videoTranscript(pageURL) { reply($0) } }
        return (try? JSONDecoder().decode(VideoTranscript.self, from: data)) ?? VideoTranscript(error: Self.unreachable)
    }

    func status() async -> [AIAccountStatus] {
        let data = await call(Data()) { proxy, reply in proxy.aiStatus { reply($0) } }
        return (try? JSONDecoder().decode([AIAccountStatus].self, from: data)) ?? []
    }

    func models(_ program: AISubscriptionProgram) async -> [AIModelInfo] {
        let data = await call(Data()) { proxy, reply in proxy.aiModels(program.rawValue) { reply($0) } }
        return (try? JSONDecoder().decode([AIModelInfo].self, from: data)) ?? []
    }

    func signIn(_ program: AISubscriptionProgram) async -> String? {
        await call(Self.unreachable) { proxy, reply in proxy.aiSignIn(program.rawValue) { reply($0) } }
    }

    func signOut(_ program: AISubscriptionProgram) async -> String? {
        await call(Self.unreachable) { proxy, reply in proxy.aiSignOut(program.rawValue) { reply($0) } }
    }

    func start(_ request: AISubscriptionRequest) async -> String {
        guard let data = try? JSONEncoder().encode(request) else { return "" }
        return await call("") { proxy, reply in proxy.aiStart(data) { reply($0) } }
    }

    func poll(_ id: String) async -> AIStreamChunk {
        let data = await call(Data()) { proxy, reply in proxy.aiPoll(id) { reply($0) } }
        return (try? JSONDecoder().decode(AIStreamChunk.self, from: data))
            ?? AIStreamChunk(text: "", done: true, error: Self.unreachable)
    }

    func cancel(_ id: String) {
        proxy(onError: {})?.aiCancel(id)
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ action: () -> Void) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        if first { action() }
    }
}

// MARK: - Keychain

/// Secrets as generic passwords in the login keychain.
enum AIKeychain {
    private static let service = "com.rtmo0.SafariPlus.ai"

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        delete(account)
        guard !trimmed.isEmpty else { return }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: "Safari+ AI key",
            kSecValueData as String: Data(trimmed.utf8),
        ]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
