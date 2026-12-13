//
//  AIClients.swift
//  Safari+
//
//  One streaming chat interface over every provider: Claude's Messages API,
//  any OpenAI-compatible server (OpenAI, Ollama, LM Studio, OpenRouter…) and
//  Apple's on-device model.
//

import Foundation
import FoundationModels

struct AIChatMessage: Codable, Identifiable, Equatable {
    enum Role: String, Codable { case user, assistant }

    var id = UUID()
    var role: Role
    var text: String
}

struct AIRequest {
    var system: String
    var messages: [AIChatMessage]
}

protocol AIClient: Sendable {
    /// Streams the reply as text fragments.
    func stream(_ request: AIRequest) -> AsyncThrowingStream<String, Error>
    /// Model identifiers the provider offers, for the settings picker.
    func listModels() async throws -> [String]
    /// The most text this model should get in one request; nil means no practical limit.
    var contextCharacterBudget: Int? { get }
}

struct AIError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

// MARK: - Server-sent events

/// Reads `data:` lines from an HTTP response body and hands each payload over.
private func readEventStream(
    _ request: URLRequest,
    continuation: AsyncThrowingStream<String, Error>.Continuation,
    handle: @escaping (String) throws -> String?
) async {
    do {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw AIError(message: "No response.") }
        guard (200..<300).contains(http.statusCode) else {
            var body = ""
            for try await line in bytes.lines { body += line; if body.count > 4000 { break } }
            throw AIError(message: apiErrorMessage(status: http.statusCode, body: body))
        }
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            if let text = try handle(payload), !text.isEmpty { continuation.yield(text) }
        }
        continuation.finish()
    } catch is CancellationError {
        continuation.finish()
    } catch {
        continuation.finish(throwing: error)
    }
}

private func apiErrorMessage(status: Int, body: String) -> String {
    if let data = body.data(using: .utf8),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
            return "\(status): \(message)"
        }
        if let message = json["error"] as? String { return "\(status): \(message)" }
    }
    switch status {
    case 401, 403: return String(localized: "The API key was not accepted (\(status)).")
    case 404: return String(localized: "The server or model was not found (404).")
    case 429: return String(localized: "Too many requests or no credit left (429).")
    default: return String(localized: "The server answered \(status).")
    }
}

private func json(_ payload: String) -> [String: Any]? {
    guard let data = payload.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

// MARK: - Claude (Anthropic Messages API, raw HTTP)

struct AnthropicClient: AIClient {
    var apiKey: String
    var model: String

    static let apiVersion = "2026-10-21"
    /// Models that accept server-side fallbacks when a safety classifier declines.
    private static let fallbackModels: Set<String> = [
        "claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5",
    ]

    var contextCharacterBudget: Int? { nil }

    private func makeRequest(path: String, method: String = "GET", body: [String: Any]? = nil, beta: String? = nil) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw AIError(message: String(localized: "Add an Anthropic API key in Settings › AI.")) }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1\(path)")!)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if let beta { request.setValue(beta, forHTTPHeaderField: "anthropic-beta") }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        request.timeoutInterval = 600
        return request
    }

    func stream(_ chat: AIRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let modelID = model.isEmpty ? AIProviderKind.anthropic.defaultModel : model
                    var body: [String: Any] = [
                        "model": modelID,
                        "max_tokens": 64000,
                        "stream": true,
                        "system": chat.system,
                        "messages": chat.messages.map { ["role": $0.role.rawValue, "content": $0.text] },
                        // Page questions are reading, not hard reasoning; medium keeps replies quick.
                        "output_config": ["effort": "medium"],
                    ]
                    var beta: String?
                    if Self.fallbackModels.contains(modelID) {
                        // A declined request is retried on a fallback model inside the same call.
                        body["fallbacks"] = "default"
                        beta = "server-side-fallback-2026-07-01"
                    }
                    let request = try makeRequest(path: "/messages", method: "POST", body: body, beta: beta)
                    await readEventStream(request, continuation: continuation) { payload in
                        guard let event = json(payload), let type = event["type"] as? String else { return nil }
                        switch type {
                        case "content_block_delta":
                            // Thinking deltas are skipped; only the answer text is shown.
                            guard let delta = event["delta"] as? [String: Any],
                                  delta["type"] as? String == "text_delta" else { return nil }
                            return delta["text"] as? String
                        case "message_delta":
                            if let delta = event["delta"] as? [String: Any], delta["stop_reason"] as? String == "refusal" {
                                return "\n\n" + String(localized: "(Claude declined to continue this answer.)")
                            }
                            return nil
                        case "error":
                            let error = event["error"] as? [String: Any]
                            throw AIError(message: error?["message"] as? String ?? String(localized: "Claude reported an error."))
                        default:
                            return nil
                        }
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func listModels() async throws -> [String] {
        let request = try makeRequest(path: "/models?limit=100")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AIError(message: apiErrorMessage(status: (response as? HTTPURLResponse)?.statusCode ?? 0,
                                                   body: String(data: data, encoding: .utf8) ?? ""))
        }
        let items = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return items.compactMap { $0["id"] as? String }
    }
}

// MARK: - OpenAI-compatible (OpenAI, Ollama, LM Studio, OpenRouter, …)

struct OpenAICompatibleClient: AIClient {
    var baseURL: String
    var apiKey: String
    var model: String

    var contextCharacterBudget: Int? {
        // Local models usually run with an 8–32K token window.
        let host = URL(string: baseURL)?.host ?? ""
        return host == "localhost" || host == "127.0.0.1" ? 24_000 : nil
    }

    private func endpoint(_ path: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: trimmed + path), url.scheme?.hasPrefix("http") == true else {
            throw AIError(message: String(localized: "The server address is not valid."))
        }
        return url
    }

    private func authorize(_ request: inout URLRequest) {
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
    }

    func stream(_ chat: AIRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !model.isEmpty else { throw AIError(message: String(localized: "Choose a model in Settings › AI.")) }
                    var request = URLRequest(url: try endpoint("/chat/completions"))
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.timeoutInterval = 600
                    authorize(&request)
                    var messages: [[String: String]] = [["role": "system", "content": chat.system]]
                    messages += chat.messages.map { ["role": $0.role.rawValue, "content": $0.text] }
                    request.httpBody = try JSONSerialization.data(withJSONObject: [
                        "model": model, "messages": messages, "stream": true,
                    ])
                    await readEventStream(request, continuation: continuation) { payload in
                        guard let event = json(payload) else { return nil }
                        if let error = event["error"] as? [String: Any] {
                            throw AIError(message: error["message"] as? String ?? "Server error.")
                        }
                        let choice = (event["choices"] as? [[String: Any]])?.first
                        return (choice?["delta"] as? [String: Any])?["content"] as? String
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func listModels() async throws -> [String] {
        var request = URLRequest(url: try endpoint("/models"))
        authorize(&request)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AIError(message: apiErrorMessage(status: (response as? HTTPURLResponse)?.statusCode ?? 0,
                                                   body: String(data: data, encoding: .utf8) ?? ""))
        }
        let items = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return items.compactMap { $0["id"] as? String }.sorted()
    }
}

// MARK: - Apple Intelligence (Foundation Models, on device)

struct AppleOnDeviceClient: AIClient {
    /// The on-device model has a 4096-token window shared by prompt and answer.
    var contextCharacterBudget: Int? { 7_000 }

    static var availabilityMessage: String? {
        switch SystemLanguageModel.default.availability {
        case .available: return nil
        case .unavailable(.deviceNotEligible): return String(localized: "This Mac does not support Apple Intelligence.")
        case .unavailable(.appleIntelligenceNotEnabled): return String(localized: "Turn on Apple Intelligence in System Settings.")
        case .unavailable(.modelNotReady): return String(localized: "The Apple Intelligence model is still downloading.")
        case .unavailable: return String(localized: "Apple Intelligence is not available.")
        }
    }

    func stream(_ chat: AIRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if let message = Self.availabilityMessage { throw AIError(message: message) }
                    let session = LanguageModelSession(instructions: chat.system)
                    // The session starts empty, so earlier turns travel inside the prompt.
                    let history = chat.messages.dropLast().map { "\($0.role == .user ? "User" : "Assistant"): \($0.text)" }
                    let question = chat.messages.last?.text ?? ""
                    let prompt = history.isEmpty ? question : history.joined(separator: "\n\n") + "\n\nUser: " + question
                    var sent = ""
                    for try await snapshot in session.streamResponse(to: prompt) {
                        let full = snapshot.content
                        // Snapshots carry the whole answer so far; pass on only what is new.
                        if full.hasPrefix(sent) {
                            continuation.yield(String(full.dropFirst(sent.count)))
                        } else {
                            continuation.yield(full)
                        }
                        sent = full
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func listModels() async throws -> [String] { ["default"] }
}
