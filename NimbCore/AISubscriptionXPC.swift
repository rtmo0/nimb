//
//  AISubscriptionXPC.swift
//  NimbCore
//
//  Models reached through a subscription the user already has: ChatGPT
//  (Plus, Pro) through OpenAI's Codex, Claude (Pro, Max) through Claude
//  Code. The sandboxed app cannot run those programs, so MediaService runs
//  them; these are the payloads that cross the connection, as JSON.
//
//  Ported from AI Studio's SubscriptionBackend (Apache-2.0).
//

import Foundation

@frozen public enum AISubscriptionProgram: String, Codable, Sendable, CaseIterable {
    /// ChatGPT, through `codex app-server`.
    case codex
    /// Claude, through `claude -p`.
    case claude

    /// The product, for messages; not translated.
    public var programName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        }
    }
}

/// Whether the program is on this Mac and signed in, and as whom.
public struct AIAccountStatus: Codable, Sendable, Equatable {
    public var program: AISubscriptionProgram
    public var installed: Bool
    public var signedIn: Bool
    public var account: String?
    public var plan: String?
    public var message: String?

    public init(program: AISubscriptionProgram, installed: Bool, signedIn: Bool,
                account: String? = nil, plan: String? = nil, message: String? = nil) {
        self.program = program
        self.installed = installed
        self.signedIn = signedIn
        self.account = account
        self.plan = plan
        self.message = message
    }
}

public struct AIModelInfo: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var efforts: [String]
    public var defaultEffort: String?

    public init(id: String, name: String, efforts: [String], defaultEffort: String? = nil) {
        self.id = id
        self.name = name
        self.efforts = efforts
        self.defaultEffort = defaultEffort
    }
}

/// One answer: the conversation is already told in `prompt`, as the program
/// starts fresh for every request.
public struct AISubscriptionRequest: Codable, Sendable {
    public var program: AISubscriptionProgram
    /// Empty: the program picks its own default.
    public var model: String
    public var effort: String?
    public var system: String
    public var prompt: String
    /// Pictures attached to the question; only ChatGPT (Codex) reads them.
    public var images: [AIImageInput]?

    public init(program: AISubscriptionProgram, model: String, effort: String?, system: String, prompt: String, images: [AIImageInput]? = nil) {
        self.program = program
        self.model = model
        self.effort = effort
        self.system = system
        self.prompt = prompt
        self.images = images
    }
}

/// A picture sent with a question: its bytes, since the helper cannot open the app's files.
public struct AIImageInput: Codable, Sendable, Equatable {
    public var name: String
    public var data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }

    /// Image types Codex reads.
    public static let fileExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"]
}

/// What an answer added since the last poll.
public struct AIStreamChunk: Codable, Sendable {
    public var text: String
    /// The model's reasoning since the last poll, as the program shows it (a readable summary).
    public var thinking: String
    /// What the program is doing now, such as "thinking" or "search:<query>"; nil when only writing.
    public var status: String?
    public var done: Bool
    public var error: String?

    public init(text: String, thinking: String = "", status: String? = nil, done: Bool, error: String? = nil) {
        self.text = text
        self.thinking = thinking
        self.status = status
        self.done = done
        self.error = error
    }

    private enum CodingKeys: String, CodingKey { case text, thinking, status, done, error }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        thinking = try container.decodeIfPresent(String.self, forKey: .thinking) ?? ""
        status = try container.decodeIfPresent(String.self, forKey: .status)
        done = try container.decode(Bool.self, forKey: .done)
        error = try container.decodeIfPresent(String.self, forKey: .error)
    }
}
