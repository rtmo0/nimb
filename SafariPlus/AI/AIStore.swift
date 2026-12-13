//
//  AIStore.swift
//  Safari+
//
//  The AI layer's configuration: the model providers the user connected,
//  which one each feature uses, and their API keys (kept in the Keychain,
//  never in preferences).
//

import Foundation
import Security
import SwiftUI

enum AIProviderKind: String, Codable, CaseIterable, Identifiable {
    case anthropic
    case openAI
    case ollama
    case lmStudio
    case openAICompatible
    case appleOnDevice

    var id: String { rawValue }

    var title: String {
        switch self {
        case .anthropic: "Claude (Anthropic)"
        case .openAI: "OpenAI"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .openAICompatible: String(localized: "OpenAI-Compatible Server")
        case .appleOnDevice: String(localized: "Apple Intelligence (on device)")
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .anthropic: "https://api.anthropic.com/v1"
        case .openAI: "https://api.openai.com/v1"
        case .ollama: "http://localhost:11434/v1"
        case .lmStudio: "http://localhost:1234/v1"
        case .openAICompatible: "https://"
        case .appleOnDevice: ""
        }
    }

    var defaultModel: String {
        switch self {
        case .anthropic: "claude-opus-5-5"
        case .openAI, .ollama, .lmStudio, .openAICompatible: ""
        case .appleOnDevice: "default"
        }
    }

    var usesKey: Bool { self == .anthropic || self == .openAI || self == .openAICompatible }
    var keyIsRequired: Bool { self == .anthropic || self == .openAI }
    var usesBaseURL: Bool { self != .appleOnDevice && self != .anthropic }
    var isLocal: Bool { self == .ollama || self == .lmStudio || self == .appleOnDevice }
}

struct AIProviderConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    var kind: AIProviderKind
    var name: String
    var baseURL: String
    var model: String

    init(kind: AIProviderKind) {
        self.kind = kind
        name = kind.title
        baseURL = kind.defaultBaseURL
        model = kind.defaultModel
    }

    var displayName: String { model.isEmpty || kind == .appleOnDevice ? name : "\(name) · \(model)" }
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

    @Published private(set) var providers: [AIProviderConfig] = []
    @Published private(set) var assignments: [AIFeature: UUID] = [:]

    private let providersKey = "ai.providers"
    private let assignmentsKey = "ai.assignments"

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: providersKey),
           let saved = try? JSONDecoder().decode([AIProviderConfig].self, from: data) {
            providers = saved
        }
        if let raw = defaults.dictionary(forKey: assignmentsKey) as? [String: String] {
            for (feature, id) in raw {
                if let feature = AIFeature(rawValue: feature), let uuid = UUID(uuidString: id) {
                    assignments[feature] = uuid
                }
            }
        }
    }

    // MARK: Providers

    func save(_ provider: AIProviderConfig, key: String?) {
        if let index = providers.firstIndex(where: { $0.id == provider.id }) {
            providers[index] = provider
        } else {
            providers.append(provider)
        }
        if let key { AIKeychain.set(key, for: provider.id) }
        persist()
    }

    func delete(_ provider: AIProviderConfig) {
        providers.removeAll { $0.id == provider.id }
        AIKeychain.delete(provider.id)
        for (feature, id) in assignments where id == provider.id {
            assignments[feature] = nil
        }
        persist()
    }

    /// The provider a feature uses: its own choice, else the first provider.
    func provider(for feature: AIFeature) -> AIProviderConfig? {
        if let id = assignments[feature], let match = providers.first(where: { $0.id == id }) {
            return match
        }
        return providers.first
    }

    func assign(_ providerID: UUID?, to feature: AIFeature) {
        assignments[feature] = providerID
        persist()
    }

    func client(for provider: AIProviderConfig) -> AIClient {
        let key = AIKeychain.get(provider.id) ?? ""
        switch provider.kind {
        case .anthropic:
            return AnthropicClient(apiKey: key, model: provider.model)
        case .openAI, .ollama, .lmStudio, .openAICompatible:
            return OpenAICompatibleClient(baseURL: provider.baseURL, apiKey: key, model: provider.model)
        case .appleOnDevice:
            return AppleOnDeviceClient()
        }
    }

    func hasKey(_ provider: AIProviderConfig) -> Bool {
        AIKeychain.get(provider.id)?.isEmpty == false
    }

    private func persist() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(providers) { defaults.set(data, forKey: providersKey) }
        defaults.set(Dictionary(uniqueKeysWithValues: assignments.map { ($0.key.rawValue, $0.value.uuidString) }),
                     forKey: assignmentsKey)
    }
}

/// API keys as generic passwords in the login keychain, one per provider.
enum AIKeychain {
    private static let service = "com.rtmo0.SafariPlus.ai"

    static func get(_ id: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for id: UUID) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        delete(id)
        guard !trimmed.isEmpty else { return }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecAttrLabel as String: "Safari+ AI key",
            kSecValueData as String: Data(trimmed.utf8),
        ]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func delete(_ id: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
