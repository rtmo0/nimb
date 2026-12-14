//
//  AIStore.swift
//  Nimb
//
//  The AI layer's configuration. Three providers: ChatGPT (signed in with
//  OpenAI's OAuth through Codex), Claude (signed in through Claude Code, or
//  an Anthropic API key) and DeepSeek (an API key). Keys stay in the
//  Keychain. One provider, chosen in Settings › AI, answers everywhere.
//

import Foundation
import NimbCore
import Security
import SwiftUI

enum AIProviderKind: String, Codable, CaseIterable, Identifiable {
    case chatGPT
    case claude
    case deepSeek

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chatGPT: "ChatGPT"
        case .claude: "Claude"
        case .deepSeek: "DeepSeek"
        }
    }

    /// The provider's logo in the asset catalog, drawn as a template.
    var logo: String {
        switch self {
        case .chatGPT: "ChatGPTLogo"
        case .claude: "ClaudeLogo"
        case .deepSeek: "DeepSeekLogo"
        }
    }

    /// The program MediaService runs for a subscription; none for a provider reached only by key.
    var program: AISubscriptionProgram? {
        switch self {
        case .chatGPT: .codex
        case .claude: .claude
        case .deepSeek: nil
        }
    }

    /// The Keychain account of the provider's API key.
    var keyAccount: String? {
        switch self {
        case .chatGPT: nil
        case .claude: AIStore.claudeKeyAccount
        case .deepSeek: "deepseek-api-key"
        }
    }
}

/// How the last Check of a provider went.
enum AICheckResult: Equatable {
    case running
    case passed(String)
    case failed(String)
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
        case .pageAssistant: "Chat"
        case .callAssistant: "Call Assistant"
        }
    }
}

@MainActor
final class AIStore: ObservableObject {
    static let shared = AIStore()

    @Published private(set) var settings: [AIProviderKind: AIProviderSettings] = [:]
    @Published private(set) var claudeAccess: ClaudeAccess = .subscription
    /// The provider that answers in the chat and the Call Assistant.
    @Published private(set) var activeProvider: AIProviderKind = .chatGPT
    @Published private(set) var checks: [AIProviderKind: AICheckResult] = [:]
    @Published private(set) var status: [AIProviderKind: AIAccountStatus] = [:]
    @Published private(set) var models: [AIProviderKind: [AIModelInfo]] = [:]
    @Published private(set) var working: Set<AIProviderKind> = []
    @Published private(set) var isRefreshing = false
    @Published var messages: [AIProviderKind: String] = [:]

    private let settingsKey = "ai.providerSettings"
    private let accessKey = "ai.claudeAccess"
    private let activeKey = "ai.activeProvider"
    static let claudeKeyAccount = "claude-api-key"

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: settingsKey),
           let saved = try? JSONDecoder().decode([String: AIProviderSettings].self, from: data) {
            for (kind, value) in saved { if let kind = AIProviderKind(rawValue: kind) { settings[kind] = value } }
        }
        if let raw = defaults.string(forKey: accessKey), let access = ClaudeAccess(rawValue: raw) { claudeAccess = access }
        if let raw = defaults.string(forKey: activeKey), let kind = AIProviderKind(rawValue: raw) {
            activeProvider = kind
        } else if let raw = (defaults.dictionary(forKey: "ai.featureProviders") as? [String: String])?["callAssistant"],
                  let kind = AIProviderKind(rawValue: raw) {
            // Before one provider answered everywhere, the Call Assistant had its own.
            activeProvider = kind
        }
        defaults.removeObject(forKey: "ai.featureProviders")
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

    var hasClaudeKey: Bool { hasKey(.claude) }

    func hasKey(_ kind: AIProviderKind) -> Bool {
        guard let account = kind.keyAccount else { return false }
        return AIKeychain.get(account)?.isEmpty == false
    }

    /// Whether the provider is reached with an API key rather than a subscription.
    func usesKey(_ kind: AIProviderKind) -> Bool {
        kind == .deepSeek || (kind == .claude && claudeAccess == .apiKey)
    }

    /// Whether the provider can answer now, as far as is known.
    func isReady(_ kind: AIProviderKind) -> Bool {
        if usesKey(kind) { return hasKey(kind) }
        return status[kind]?.signedIn == true
    }

    /// True only when it is known that the provider cannot answer: no key, or a check found it signed out.
    /// Before the first check it is not known, and nothing is said.
    func needsConnecting(_ kind: AIProviderKind) -> Bool {
        if usesKey(kind) { return !hasKey(kind) }
        guard let known = status[kind] else { return false }
        return !known.signedIn
    }

    /// The provider every feature uses.
    func provider(for feature: AIFeature) -> AIProviderKind? { activeProvider }

    func setActiveProvider(_ kind: AIProviderKind) {
        activeProvider = kind
        persist()
    }

    func client(for kind: AIProviderKind) -> AIClient {
        let chosen = settings(for: kind)
        let effort = chosen.effort.isEmpty ? nil : chosen.effort
        switch kind {
        case .deepSeek:
            return DeepSeekClient(apiKey: AIKeychain.get(kind.keyAccount ?? "") ?? "", model: chosen.model)
        case .claude where claudeAccess == .apiKey:
            return AnthropicClient(apiKey: AIKeychain.get(Self.claudeKeyAccount) ?? "", model: chosen.model, effort: effort)
        default:
            return SubscriptionClient(program: kind.program ?? .codex, model: chosen.model, effort: effort)
        }
    }

    /// Efforts the chosen model offers; none for a provider without them.
    func efforts(for kind: AIProviderKind) -> [String] {
        if kind == .deepSeek { return [] }
        let chosen = settings(for: kind)
        return models[kind]?.first { $0.id == chosen.model }?.efforts
            ?? (kind == .claude ? ["low", "medium", "high", "xhigh", "max"] : ["low", "medium", "high"])
    }

    /// Sends the provider a short real request and keeps how it went.
    func check(_ kind: AIProviderKind) {
        guard checks[kind] != .running else { return }
        checks[kind] = .running
        let client = client(for: kind)
        Task {
            var reply = ""
            do {
                let request = AIRequest(system: "Answer in one short sentence.",
                                        messages: [AIChatMessage(role: .user, text: "Reply with the word OK and the name of the model you are.")])
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { @MainActor in
                        for try await fragment in client.stream(request) { reply += fragment }
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(90))
                        throw AIError(message: String(localized: "No answer in 90 seconds."))
                    }
                    try await group.next()
                    group.cancelAll()
                }
                let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                checks[kind] = text.isEmpty
                    ? .failed(String(localized: "The model answered with no text."))
                    : .passed(String(text.prefix(200)))
            } catch {
                checks[kind] = .failed(error.localizedDescription)
            }
        }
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

    func setClaudeKey(_ key: String) { setKey(key, for: .claude) }

    func setKey(_ key: String, for kind: AIProviderKind) {
        guard let account = kind.keyAccount else { return }
        AIKeychain.set(key, for: account)
        checks[kind] = nil
        objectWillChange.send()
        if kind == .deepSeek { Task { await refreshDeepSeekModels() } }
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
            guard let program = kind.program else { continue }
            let list = await AIServiceClient.shared.models(program)
            if !list.isEmpty { models[kind] = list }
        }
        if models[.claude] == nil { models[.claude] = AIServiceClient.claudeModelsFallback }
        await refreshDeepSeekModels()
    }

    /// DeepSeek lists its models for a key; before that, the two it has long offered.
    private func refreshDeepSeekModels() async {
        if hasKey(.deepSeek), let list = try? await DeepSeekClient.models(apiKey: AIKeychain.get(AIProviderKind.deepSeek.keyAccount ?? "") ?? ""),
           !list.isEmpty {
            models[.deepSeek] = list
        } else if models[.deepSeek] == nil {
            models[.deepSeek] = DeepSeekClient.fallbackModels
        }
    }

    func signIn(_ kind: AIProviderKind) {
        guard !working.contains(kind) else { return }
        working.insert(kind)
        messages[kind] = String(localized: "Finish signing in in your browser…")
        Task {
            let error = await AIServiceClient.shared.signIn(kind.program ?? .codex)
            working.remove(kind)
            messages[kind] = error
            await refresh()
        }
    }

    func signOut(_ kind: AIProviderKind) {
        guard !working.contains(kind) else { return }
        working.insert(kind)
        Task {
            let error = await AIServiceClient.shared.signOut(kind.program ?? .codex)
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
        defaults.set(activeProvider.rawValue, forKey: activeKey)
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

    private static let unreachable = String(localized: "Nimb could not reach its helper service.")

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
    private static let service = "com.rtmo0.Nimb.ai"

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
            kSecAttrLabel as String: "Nimb AI key",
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
