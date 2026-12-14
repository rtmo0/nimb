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
    /// What the model thought before answering, as it shows it; never sent back to it.
    var thinking: String?
    /// How long it thought, in seconds.
    var thinkingDuration: Double?

    init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

/// A piece of a streamed reply.
enum AIStreamEvent: Sendable {
    case text(String)
    case thinking(String)
    /// What the model is doing now, such as "thinking" or "search"; nil once it writes the answer.
    case status(String?)
}

struct AIRequest {
    var system: String
    var messages: [AIChatMessage]
    /// Pictures that go with the last message.
    var images: [AIImageInput] = []
}

protocol AIClient: Sendable {
    /// Streams the reply: the model's thinking, where it shows it, and the answer.
    func events(_ request: AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error>
    /// The most text this model should get in one request; nil means no practical limit.
    var contextCharacterBudget: Int? { get }
}

extension AIClient {
    /// Streams the answer alone, as text fragments.
    func stream(_ request: AIRequest) -> AsyncThrowingStream<String, Error> {
        let events = events(request)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        if case .text(let text) = event { continuation.yield(text) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

struct AIError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

// MARK: - Server-sent events

/// Reads `data:` lines from an HTTP response body and hands each payload over.
private func readEventStream(
    _ request: URLRequest,
    continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation,
    handle: @escaping (String) throws -> [AIStreamEvent]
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
            for event in try handle(payload) {
                switch event {
                case .text(let text) where text.isEmpty, .thinking(let text) where text.isEmpty: continue
                default: continuation.yield(event)
                }
            }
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

/// Puts each thinking block after the first on a paragraph of its own.
private final class ThinkingBlocks: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var pending = false

    func started() { lock.withLock { count += 1; pending = true } }

    func prefix() -> String {
        lock.withLock {
            defer { pending = false }
            return pending && count > 1 ? "\n\n" : ""
        }
    }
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

    func events(_ chat: AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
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
                        // The thinking is hidden by default on current models; a summary of it is shown in the chat.
                        "thinking": ["type": "adaptive", "display": "summarized"],
                    ]
                    var beta: String?
                    if Self.fallbackModels.contains(modelID) {
                        // A declined request is retried on a fallback model inside the same call.
                        body["fallbacks"] = "default"
                        beta = "server-side-fallback-2026-07-01"
                    }
                    let request = try makeRequest(path: "/messages", method: "POST", body: body, beta: beta)
                    let blocks = ThinkingBlocks()
                    await readEventStream(request, continuation: continuation) { payload in
                        guard let event = json(payload), let type = event["type"] as? String else { return [] }
                        switch type {
                        case "content_block_start":
                            if (event["content_block"] as? [String: Any])?["type"] as? String == "thinking" { blocks.started() }
                            return []
                        case "content_block_delta":
                            guard let delta = event["delta"] as? [String: Any] else { return [] }
                            switch delta["type"] as? String {
                            case "text_delta":
                                return [.text(delta["text"] as? String ?? "")]
                            case "thinking_delta":
                                guard let text = delta["thinking"] as? String, !text.isEmpty else { return [] }
                                return [.thinking(blocks.prefix() + text)]
                            default:
                                return []
                            }
                        case "message_delta":
                            if let delta = event["delta"] as? [String: Any], delta["stop_reason"] as? String == "refusal" {
                                return [.text("\n\n" + String(localized: "(Claude declined to continue this answer.)"))]
                            }
                            return []
                        case "error":
                            let error = event["error"] as? [String: Any]
                            throw AIError(message: error?["message"] as? String ?? String(localized: "Claude reported an error."))
                        default:
                            return []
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

    func events(_ chat: AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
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
                        guard let event = json(payload) else { return [] }
                        if let error = event["error"] as? [String: Any] {
                            throw AIError(message: error["message"] as? String ?? String(localized: "DeepSeek reported an error."))
                        }
                        // The reasoner streams its thinking (reasoning_content) before the answer.
                        let choice = (event["choices"] as? [[String: Any]])?.first
                        let delta = choice?["delta"] as? [String: Any]
                        var events: [AIStreamEvent] = []
                        if let thinking = delta?["reasoning_content"] as? String { events.append(.thinking(thinking)) }
                        if let text = delta?["content"] as? String { events.append(.text(text)) }
                        return events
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

    func events(_ chat: AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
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
                    var lastStatus: String?
                    while !Task.isCancelled {
                        let chunk = await service.poll(id)
                        if chunk.status != lastStatus {
                            lastStatus = chunk.status
                            continuation.yield(.status(chunk.status))
                        }
                        if !chunk.thinking.isEmpty { continuation.yield(.thinking(chunk.thinking)) }
                        if !chunk.text.isEmpty { continuation.yield(.text(chunk.text)) }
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
