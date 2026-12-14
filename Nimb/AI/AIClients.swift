//
//  AIClients.swift
//  Nimb
//
//  One streaming chat interface over the providers: ChatGPT and Claude by
//  subscription (Codex and Claude Code, run by MediaService), Claude's
//  Messages API with a key, and DeepSeek's API with a key.
//

import Foundation
import NimbCore

struct AIChatMessage: Codable, Identifiable, Equatable {
    enum Role: String, Codable { case user, assistant }

    var id = UUID()
    var role: Role
    var text: String
}

struct AIRequest {
    var system: String
    var messages: [AIChatMessage]
    /// Pictures that go with the last message.
    var images: [AIImageInput] = []
}

protocol AIClient: Sendable {
    /// Streams the reply as text fragments.
    func stream(_ request: AIRequest) -> AsyncThrowingStream<String, Error>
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
    var effort: String?

    static let defaultModel = "claude-opus-5-5"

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
                    let modelID = Self.apiModel(model)
                    var body: [String: Any] = [
                        "model": modelID,
                        "max_tokens": 64000,
                        "stream": true,
                        "system": chat.system,
                        "messages": chat.messages.map { ["role": $0.role.rawValue, "content": $0.text] },
                        // Page questions are reading, not hard reasoning; medium keeps replies quick.
                        "output_config": ["effort": effort ?? "medium"],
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

    /// Claude Code's family names ("opus") mean the newest model of the family; the API wants an id.
    static func apiModel(_ model: String) -> String {
        switch model {
        case "", "opus": defaultModel
        case "sonnet": "claude-sonnet-5-5"
        case "haiku": "claude-haiku-5-5"
        case "fable": "claude-fable-5-2"
        default: model
        }
    }
}

// MARK: - DeepSeek (OpenAI-compatible API with a key)

struct DeepSeekClient: AIClient {
    var apiKey: String
    var model: String

    static let baseURL = "https://api.deepseek.com"
    static let defaultModel = "deepseek-chat"
    static let fallbackModels = [
        AIModelInfo(id: "deepseek-chat", name: "DeepSeek Chat", efforts: []),
        AIModelInfo(id: "deepseek-reasoner", name: "DeepSeek Reasoner", efforts: []),
    ]

    var contextCharacterBudget: Int? { 400_000 }

    private static func request(_ path: String, apiKey: String, body: [String: Any]? = nil) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw AIError(message: String(localized: "Add a DeepSeek API key in Settings › AI.")) }
        var request = URLRequest(url: URL(string: baseURL + path)!)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        request.timeoutInterval = body == nil ? 30 : 600
        return request
    }

    /// The models this key may use.
    static func models(apiKey: String) async throws -> [AIModelInfo] {
        let (data, response) = try await URLSession.shared.data(for: request("/models", apiKey: apiKey))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw AIError(message: apiErrorMessage(status: status, body: String(decoding: data, as: UTF8.self)))
        }
        let list = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return list.compactMap { $0["id"] as? String }.sorted().map { id in
            AIModelInfo(id: id, name: fallbackModels.first { $0.id == id }?.name ?? id, efforts: [])
        }
    }

    func stream(_ chat: AIRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard chat.images.isEmpty else {
                        throw AIError(message: String(localized: "DeepSeek does not read pictures. Choose ChatGPT or Claude in Settings › AI for them."))
                    }
                    var messages: [[String: String]] = []
                    if !chat.system.isEmpty { messages.append(["role": "system", "content": chat.system]) }
                    messages += chat.messages.map { ["role": $0.role.rawValue, "content": $0.text] }
                    let body: [String: Any] = [
                        "model": model.isEmpty ? Self.defaultModel : model,
                        "messages": messages,
                        "stream": true,
                    ]
                    let request = try Self.request("/chat/completions", apiKey: apiKey, body: body)
                    await readEventStream(request, continuation: continuation) { payload in
                        guard let event = json(payload) else { return nil }
                        if let error = event["error"] as? [String: Any] {
                            throw AIError(message: error["message"] as? String ?? String(localized: "DeepSeek reported an error."))
                        }
                        // The reasoner's thinking (reasoning_content) is skipped; only the answer is shown.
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
}

// MARK: - By subscription (Codex, Claude Code)

/// ChatGPT or Claude through the program MediaService runs, signed in with the user's subscription.
struct SubscriptionClient: AIClient {
    var program: AISubscriptionProgram
    var model: String
    var effort: String?

    var contextCharacterBudget: Int? { nil }

    /// The conversation as one prompt, for a new run: the earlier turns go in as text, the oldest first left out
    /// past `limit` bytes. AI Studio's SubscriptionBackend.prompt.
    static func prompt(messages: [AIChatMessage], limit: Int = 4_000_000) -> String {
        var earlier = messages.dropLast().compactMap { message -> String? in
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return (message.role == .user ? "User: " : "You: ") + text
        }
        var size = earlier.reduce(0) { $0 + $1.utf8.count } + (messages.last?.text.utf8.count ?? 0)
        while size > limit, !earlier.isEmpty { size -= earlier.removeFirst().utf8.count }
        let last = messages.last?.text ?? ""
        if earlier.isEmpty { return last }
        return "The conversation so far:\n" + earlier.joined(separator: "\n\n") + "\n\nNow answer this:\n" + last
    }

    func stream(_ chat: AIRequest) -> AsyncThrowingStream<String, Error> {
        var system = chat.system
        var prompt = Self.prompt(messages: chat.messages)
        // Claude Code takes its instructions as an argument, and arguments are limited in size: a long page
        // goes in the prompt instead.
        if program == .claude, system.utf8.count > 100_000 {
            prompt = system + "\n\n" + prompt
            system = ""
        }
        let request = AISubscriptionRequest(program: program, model: model, effort: effort, system: system, prompt: prompt,
                                            images: chat.images.isEmpty ? nil : chat.images)
        return AsyncThrowingStream { continuation in
            let task = Task {
                let service = AIServiceClient.shared
                let id = await service.start(request)
                guard !id.isEmpty else {
                    continuation.finish(throwing: AIError(message: String(localized: "Nimb could not reach its helper service.")))
                    return
                }
                await withTaskCancellationHandler {
                    while !Task.isCancelled {
                        let chunk = await service.poll(id)
                        if !chunk.text.isEmpty { continuation.yield(chunk.text) }
                        if chunk.done {
                            if let error = chunk.error {
                                continuation.finish(throwing: AIError(message: error))
                            } else {
                                continuation.finish()
                            }
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(120))
                    }
                    continuation.finish()
                } onCancel: {
                    service.cancel(id)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
