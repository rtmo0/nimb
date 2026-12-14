//
//  AIRunner.swift
//  MediaService
//
//  Runs Claude Code and Codex for the app, signed in with the user's own
//  subscription. Nimb never sees or keeps the login: each program keeps
//  it in its own home (~/.claude, ~/.codex), as when used in Terminal.
//  Like AI Studio's SubscriptionBackend (Apache-2.0), from which this is
//  ported, it answers in words only: Claude Code runs with its tools off,
//  Codex read-only with nothing approved, each in a new empty folder.
//

import Foundation
import NimbCore

struct AIRunnerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Finding the programs

enum AIPrograms {
    static var home: String { NSHomeDirectory() }

    static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        environment["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if environment["LANG"] == nil { environment["LANG"] = "en_US.UTF-8" }
        environment["NO_COLOR"] = "1"
        return environment
    }

    static let extensionFolders = [".vscode/extensions", ".vscode-insiders/extensions", ".cursor/extensions", ".windsurf/extensions"]

    /// Where each vendor's installer, AI Studio or an editor's extension puts the program, in the order they are tried.
    static func copies(_ program: AISubscriptionProgram) -> [String] {
        let local = #""$HOME"/.local/bin/\#(program.rawValue)"#
        switch program {
        case .claude:
            return [local, #""$HOME"/.claude/local/claude"#, #""$HOME"/.ai-studio/agents/claude-acp/*/claude"#]
                + extensionFolders.map { #""$HOME"/\#($0)/anthropic.claude-code-*/resources/native-binary/claude"# }
        case .codex:
            return [local, #""$HOME"/.ai-studio/agents/codex/*/codex-*-apple-darwin"#]
                + extensionFolders.map { #""$HOME"/\#($0)/openai.chatgpt-*/bin/macos-*/codex"# }
        }
    }

    /// The program's path: on the PATH, else the newest of `copies` that is there.
    static func locate(_ program: AISubscriptionProgram) async -> String? {
        let name = program.rawValue
        let places = copies(program).map { #"ls -d \#($0) 2>/dev/null | sort -V | tail -n 1"# }.joined(separator: "; ")
        let script = #"program="$(command -v \#(name) 2>/dev/null || { \#(places); } | head -n 1)"; [ -n "$program" ] && echo "$program""#
        guard let result = try? await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                                        environment: environment) else { return nil }
        let path = result.stdout.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    static func notInstalled(_ program: AISubscriptionProgram) -> String {
        switch program {
        case .codex:
            "Codex isn’t installed on this Mac. Install the ChatGPT/Codex extension in VS Code, or Codex from github.com/openai/codex."
        case .claude:
            "Claude Code isn’t installed on this Mac. Install it with: curl -fsSL https://claude.ai/install.sh | bash"
        }
    }

    /// A new empty folder for one run, so there is nothing of the user's for the program to look at.
    static func emptyFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NimbAI-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func open(_ url: String) {
        guard let parsed = URL(string: url), parsed.scheme == "https" else { return }
        Task {
            _ = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: [parsed.absoluteString],
                                             environment: environment)
        }
    }
}

// MARK: - Waiting for one result

/// A value given once, from any thread, to whoever waits for it.
final class Waiter<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?

    func resolve(_ outcome: Result<Value, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = outcome
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: outcome)
    }

    func wait(timeout: TimeInterval) async throws -> Value {
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.resolve(.failure(AIRunnerError("No answer in time.")))
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

// MARK: - Codex's app-server

/// `codex app-server`: JSON-RPC, one message per line on its standard input and output — what Codex's editor
/// extensions speak. AI Studio's CodexAppServerSession, cut down to a model's thread.
final class CodexServer: @unchecked Sendable {
    typealias Object = [String: Any]

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Object, Error>] = [:]
    private var ended = false
    private var errorTail = ""
    private var handler: ((String, Object) -> Void)?
    private let folder: URL

    init(executable: String) throws {
        folder = try AIPrograms.emptyFolder()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server"]
        process.environment = AIPrograms.environment
        process.currentDirectoryURL = folder
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let reader = LineReader { [weak self] line in self?.received(line) }
        let errorReader = LineReader { [weak self] line in self?.receivedError(line) }
        // At the end of the output, the handler is taken off: left on, it is called again and again for nothing.
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { reader.consume(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { errorReader.consume(data) }
        }
        process.terminationHandler = { [weak self] _ in self?.serverEnded() }
        try process.run()
    }

    deinit { close() }

    /// Notifications as they come; `ended` when the server has gone.
    func onNotification(_ handler: @escaping (String, Object) -> Void) {
        lock.withLock { self.handler = handler }
    }

    var lastErrors: String { lock.withLock { errorTail } }

    func connect() async throws {
        _ = try await request("initialize", ["clientInfo": ["name": "safari_plus", "title": "Nimb", "version": "1.0"]])
        try notify("initialized")
    }

    func request(_ method: String, _ params: Object = [:]) async throws -> Object {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if ended {
                lock.unlock()
                continuation.resume(throwing: AIRunnerError(endedMessage))
                return
            }
            let id = nextID
            nextID += 1
            pending[id] = continuation
            lock.unlock()
            do {
                try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            } catch {
                if let waiting = lock.withLock({ pending.removeValue(forKey: id) }) { waiting.resume(throwing: error) }
            }
        }
    }

    func notify(_ method: String, _ params: Object = [:]) throws {
        try write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    func close() {
        if process.isRunning { process.terminate() }
        try? input.fileHandleForWriting.close()
        try? FileManager.default.removeItem(at: folder)
    }

    private var endedMessage: String {
        let tail = errorTail.split(separator: "\n").suffix(3).joined(separator: "\n")
        return tail.isEmpty ? "Codex ended without an answer." : "Codex ended without an answer: \(tail)"
    }

    private func write(_ message: Object) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try writeLock.withLock { try input.fileHandleForWriting.write(contentsOf: data) }
    }

    private func received(_ line: String) {
        guard line.first == "{", let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? Object else { return }
        if let method = message["method"] as? String {
            let params = message["params"] as? Object ?? [:]
            if let id = message["id"] {
                answer(id: id, method: method)
            } else {
                lock.withLock { handler }?(method, params)
            }
        } else if let id = (message["id"] as? NSNumber)?.intValue {
            guard let waiting = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
            if let error = message["error"] as? Object {
                waiting.resume(throwing: AIRunnerError(error["message"] as? String ?? "Codex reported an error."))
            } else {
                waiting.resume(returning: message["result"] as? Object ?? [:])
            }
        }
    }

    /// What Codex asks: nothing is run, changed or granted from here.
    private func answer(id: Any, method: String) {
        let result: Object? = switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval": ["decision": "decline"]
        case "applyPatchApproval", "execCommandApproval": ["decision": "denied"]
        case "item/permissions/requestApproval": ["permissions": [String: Any]()]
        case "item/tool/requestUserInput": ["answers": [String: Any]()]
        case "mcpServer/elicitation/request": ["action": "decline"]
        default: nil
        }
        if let result {
            try? write(["jsonrpc": "2.0", "id": id, "result": result])
        } else {
            try? write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }

    private func receivedError(_ line: String) {
        lock.withLock { errorTail = String((errorTail + line + "\n").suffix(4000)) }
    }

    private func serverEnded() {
        lock.lock()
        ended = true
        let waiting = pending
        pending.removeAll()
        let message = endedMessage
        let handler = handler
        lock.unlock()
        for continuation in waiting.values { continuation.resume(throwing: AIRunnerError(message)) }
        handler?("ended", [:])
    }

    // MARK: Account

    /// The ChatGPT account Codex is signed in with, if any.
    func account() async throws -> (signedIn: Bool, email: String?, plan: String?) {
        let result = try await request("account/read", [:])
        if let account = result["account"] as? Object {
            return (true, account["email"] as? String, account["planType"] as? String)
        }
        return (result["requiresOpenaiAuth"] as? Bool == false, nil, nil)
    }
}

// MARK: - Claude Code's stream-json

/// Reads a turn in Claude Code's stream-json: the answer and the thinking as they stream, and a failure.
/// AI Studio's SubscriptionReader.
final class ClaudeStreamReader: @unchecked Sendable {
    enum Piece {
        case text(String)
        case thinking(String)
    }

    private let lock = NSLock()
    private var streamed = false
    private var streamedThinking = false
    /// A new thinking block after text or another block starts on its own paragraph.
    private var thinkingBlockStarted = false
    private(set) var finished = false
    private(set) var failure: String?

    func handle(_ line: String) -> Piece? {
        guard line.first == "{", let data = line.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return lock.withLock { () -> Piece? in
            switch event["type"] as? String {
            case "stream_event":
                guard let inner = event["event"] as? [String: Any] else { return nil }
                if inner["type"] as? String == "content_block_start",
                   (inner["content_block"] as? [String: Any])?["type"] as? String == "thinking" {
                    thinkingBlockStarted = true
                    return nil
                }
                guard inner["type"] as? String == "content_block_delta",
                      let delta = inner["delta"] as? [String: Any] else { return nil }
                switch delta["type"] as? String {
                case "text_delta":
                    guard let text = delta["text"] as? String, !text.isEmpty else { return nil }
                    streamed = true
                    return .text(text)
                case "thinking_delta":
                    guard var text = delta["thinking"] as? String, !text.isEmpty else { return nil }
                    if thinkingBlockStarted, streamedThinking { text = "\n\n" + text }
                    thinkingBlockStarted = false
                    streamedThinking = true
                    return .thinking(text)
                default:
                    return nil
                }
            case "assistant":
                guard let message = event["message"] as? [String: Any],
                      let content = message["content"] as? [[String: Any]] else { return nil }
                if !streamedThinking, !streamed {
                    // Without partial messages: the thinking now, the answer from the result event.
                    let thinking = content.filter { $0["type"] as? String == "thinking" }
                        .compactMap { $0["thinking"] as? String }.filter { !$0.isEmpty }.joined(separator: "\n\n")
                    if !thinking.isEmpty {
                        streamedThinking = true
                        return .thinking(thinking)
                    }
                }
                guard !streamed else { return nil }
                let text = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
                if text.isEmpty { return nil }
                streamed = true
                return .text(text)
            case "result":
                finished = true
                let isError = event["is_error"] as? Bool == true || (event["subtype"] as? String).map { $0 != "success" } == true
                if isError {
                    // Such as "Not logged in · Please run /login".
                    let said = event["result"] as? String ?? event["error"] as? String ?? ""
                    failure = said.isEmpty ? "Claude Code failed." : said
                } else if !streamed, let result = event["result"] as? String, !result.isEmpty {
                    streamed = true
                    return .text(result)
                }
                return nil
            default:
                return nil
            }
        }
    }
}

// MARK: - Answers

/// One answer in progress: its text waits here between the app's polls.
final class AIJob: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""
    private var thinking = ""
    private var hasThought = false
    private var thinkingBreak = false
    private var status: String?
    private var done = false
    private var error: String?
    private var cancelled = false
    private var onCancel: (() -> Void)?
    let started = Date()

    func append(_ text: String) { lock.withLock { buffer += text } }
    func appendThinking(_ text: String) {
        guard !text.isEmpty else { return }
        lock.withLock {
            if thinkingBreak, hasThought { thinking += "\n\n" }
            thinkingBreak = false
            hasThought = true
            thinking += text
        }
    }

    /// The next thinking starts a paragraph of its own.
    func breakThinking() { lock.withLock { thinkingBreak = true } }

    /// What the program is doing now; nil when it is writing the answer.
    func setStatus(_ status: String?) { lock.withLock { self.status = status } }

    func finish(_ error: String? = nil) {
        lock.withLock {
            guard !done else { return }
            done = true
            if !cancelled { self.error = error }
        }
    }

    var isDone: Bool { lock.withLock { done } }

    func take() -> AIStreamChunk {
        lock.withLock {
            let chunk = AIStreamChunk(text: buffer, thinking: thinking, status: status, done: done, error: error)
            buffer = ""
            thinking = ""
            return chunk
        }
    }

    func whenCancelled(_ action: @escaping () -> Void) {
        let now = lock.withLock { () -> Bool in
            if cancelled { return true }
            onCancel = action
            return false
        }
        if now { action() }
    }

    func cancel() {
        let action = lock.withLock { () -> (() -> Void)? in
            cancelled = true
            defer { onCancel = nil }
            return onCancel
        }
        action?()
        finish()
    }
}

actor AIRunner {
    static let shared = AIRunner()

    private var jobs: [String: AIJob] = [:]

    // MARK: Status and sign-in

    func status() async -> [AIAccountStatus] {
        async let codex = codexStatus()
        async let claude = claudeStatus()
        return await [codex, claude]
    }

    private func codexStatus() async -> AIAccountStatus {
        guard let path = await AIPrograms.locate(.codex) else {
            return AIAccountStatus(program: .codex, installed: false, signedIn: false, message: AIPrograms.notInstalled(.codex))
        }
        do {
            let server = try CodexServer(executable: path)
            defer { server.close() }
            try await server.connect()
            let account = try await server.account()
            return AIAccountStatus(program: .codex, installed: true, signedIn: account.signedIn, account: account.email, plan: account.plan)
        } catch {
            return AIAccountStatus(program: .codex, installed: true, signedIn: false, message: error.localizedDescription)
        }
    }

    private func claudeStatus() async -> AIAccountStatus {
        guard let path = await AIPrograms.locate(.claude) else {
            return AIAccountStatus(program: .claude, installed: false, signedIn: false, message: AIPrograms.notInstalled(.claude))
        }
        let result = try? await ProcessRunner.run(URL(fileURLWithPath: path), arguments: ["auth", "status", "--json"],
                                                  environment: AIPrograms.environment)
        guard let data = result?.stdout.data(using: .utf8),
              let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return AIAccountStatus(program: .claude, installed: true, signedIn: false,
                                   message: result?.stderr.isEmpty == false ? result?.stderr : nil)
        }
        let plan = status["subscriptionType"] as? String ?? status["planTier"] as? String
        return AIAccountStatus(program: .claude, installed: true, signedIn: status["loggedIn"] as? Bool == true,
                               account: status["email"] as? String, plan: plan)
    }

    /// Signs the program in with the vendor's own OAuth in the browser.
    func signIn(_ program: AISubscriptionProgram) async throws {
        guard let path = await AIPrograms.locate(program) else { throw AIRunnerError(AIPrograms.notInstalled(program)) }
        switch program {
        case .codex:
            let server = try CodexServer(executable: path)
            defer { server.close() }
            let completed = Waiter<Void>()
            server.onNotification { method, params in
                switch method {
                case "account/login/completed":
                    if params["success"] as? Bool == true {
                        completed.resolve(.success(()))
                    } else {
                        completed.resolve(.failure(AIRunnerError(params["error"] as? String ?? "ChatGPT sign-in did not finish.")))
                    }
                case "ended":
                    completed.resolve(.failure(AIRunnerError("Codex ended before the sign-in finished.")))
                default:
                    break
                }
            }
            try await server.connect()
            let started = try await server.request("account/login/start", ["type": "chatgpt"])
            guard let url = started["authUrl"] as? String else { throw AIRunnerError("Codex gave no sign-in page.") }
            AIPrograms.open(url)
            // Codex listens on a local port for the browser to come back with the login.
            try await completed.wait(timeout: 600)
        case .claude:
            // Claude Code opens the browser itself and waits for it to come back.
            let handle = ProcessHandle()
            let timeout = DispatchWorkItem { handle.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: timeout)
            let lines = Lines()
            let status = try await ProcessRunner.stream(
                URL(fileURLWithPath: path), arguments: ["auth", "login", "--claudeai"], environment: AIPrograms.environment,
                handle: handle, onStdout: { lines.add($0) }, onStderr: { lines.add($0) })
            timeout.cancel()
            guard status == 0 else {
                throw AIRunnerError(lines.tail.isEmpty ? "Claude sign-in did not finish." : lines.tail)
            }
        }
    }

    func signOut(_ program: AISubscriptionProgram) async throws {
        guard let path = await AIPrograms.locate(program) else { throw AIRunnerError(AIPrograms.notInstalled(program)) }
        switch program {
        case .codex:
            let server = try CodexServer(executable: path)
            defer { server.close() }
            try await server.connect()
            _ = try await server.request("account/logout", [:])
        case .claude:
            let result = try await ProcessRunner.run(URL(fileURLWithPath: path), arguments: ["auth", "logout"],
                                                     environment: AIPrograms.environment)
            if result.status != 0 { throw AIRunnerError(result.stderr.isEmpty ? result.stdout : result.stderr) }
        }
    }

    // MARK: Models

    /// Claude Code's names that follow each family's newest model, then the models by version.
    static let claudeModels: [AIModelInfo] = {
        let efforts = ["low", "medium", "high", "xhigh", "max"]
        let families = ["opus", "sonnet", "haiku", "fable"].map {
            AIModelInfo(id: $0, name: $0.prefix(1).uppercased() + $0.dropFirst() + " · newest", efforts: efforts)
        }
        let versions = [("claude-opus-5-5", "Opus 5.5"), ("claude-sonnet-5-5", "Sonnet 5.5"),
                        ("claude-haiku-5-5", "Haiku 5.5"), ("claude-fable-5-2", "Fable 5.2")].map {
            AIModelInfo(id: $0.0, name: $0.1, efforts: efforts)
        }
        return families + versions
    }()

    func models(_ program: AISubscriptionProgram) async -> [AIModelInfo] {
        switch program {
        case .claude:
            return Self.claudeModels
        case .codex:
            guard let path = await AIPrograms.locate(.codex), let server = try? CodexServer(executable: path) else { return [] }
            defer { server.close() }
            guard (try? await server.connect()) != nil,
                  let result = try? await server.request("model/list", [:]),
                  let list = result["data"] as? [[String: Any]] else { return [] }
            return list.compactMap { model in
                guard model["hidden"] as? Bool != true,
                      let id = model["model"] as? String ?? model["id"] as? String else { return nil }
                let efforts = (model["supportedReasoningEfforts"] as? [[String: Any]] ?? []).compactMap { $0["reasoningEffort"] as? String }
                return AIModelInfo(id: id, name: model["displayName"] as? String ?? id, efforts: efforts,
                                   defaultEffort: model["defaultReasoningEffort"] as? String)
            }
        }
    }

    // MARK: Answers

    func start(_ request: AISubscriptionRequest) -> String {
        // Answers the app stopped asking about are let go.
        for (id, job) in jobs where Date().timeIntervalSince(job.started) > 3600 {
            job.cancel()
            jobs[id] = nil
        }
        let id = UUID().uuidString
        let job = AIJob()
        // Until the first words, the program is reading and thinking.
        job.setStatus("thinking")
        jobs[id] = job
        Task.detached {
            do {
                switch request.program {
                case .codex: try await Self.runCodex(request, job: job)
                case .claude: try await Self.runClaude(request, job: job)
                }
                job.finish()
            } catch {
                job.finish(error.localizedDescription)
            }
        }
        return id
    }

    func poll(_ id: String) -> AIStreamChunk {
        guard let job = jobs[id] else { return AIStreamChunk(text: "", done: true, error: "The answer is gone.") }
        let chunk = job.take()
        if chunk.done { jobs[id] = nil }
        return chunk
    }

    func cancel(_ id: String) {
        jobs.removeValue(forKey: id)?.cancel()
    }

    private static func runClaude(_ request: AISubscriptionRequest, job: AIJob) async throws {
        guard let path = await AIPrograms.locate(.claude) else { throw AIRunnerError(AIPrograms.notInstalled(.claude)) }
        var arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--include-partial-messages", "--tools", "", "--strict-mcp-config", "--setting-sources", "",
                         "--no-session-persistence", "--disable-slash-commands",
                         // Newer models hide their thinking unless summaries are asked for; the chat shows them.
                         "--settings", #"{"showThinkingSummaries":true}"#]
        let model = request.model.trimmingCharacters(in: .whitespaces)
        if !model.isEmpty { arguments += ["--model", model] }
        if let effort = request.effort, !effort.isEmpty { arguments += ["--effort", effort] }
        if !request.system.isEmpty { arguments += ["--system-prompt", request.system] }

        let line: [String: Any] = ["type": "user", "message": ["role": "user", "content": request.prompt]]
        var input = try JSONSerialization.data(withJSONObject: line)
        input.append(0x0A)

        let folder = try AIPrograms.emptyFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let handle = ProcessHandle()
        job.whenCancelled { handle.cancel() }
        let reader = ClaudeStreamReader()
        let errors = Lines()
        let status = try await ProcessRunner.stream(
            URL(fileURLWithPath: path), arguments: arguments, environment: AIPrograms.environment,
            currentDirectory: folder, input: input, handle: handle,
            onStdout: { line in
                switch reader.handle(line) {
                case .text(let text):
                    job.setStatus(nil)
                    job.append(text)
                case .thinking(let text):
                    job.setStatus("thinking")
                    job.appendThinking(text)
                case nil: break
                }
            },
            onStderr: { errors.add($0) })
        if handle.isCancelled { return }
        if let failure = reader.failure { throw AIRunnerError(failure) }
        if !reader.finished {
            let tail = errors.tail
            throw AIRunnerError(tail.isEmpty ? "Claude Code ended without an answer (\(status))." : "Claude Code ended without an answer: \(tail)")
        }
    }

    private static func runCodex(_ request: AISubscriptionRequest, job: AIJob) async throws {
        guard let path = await AIPrograms.locate(.codex) else { throw AIRunnerError(AIPrograms.notInstalled(.codex)) }
        let server = try CodexServer(executable: path)
        defer { server.close() }
        job.whenCancelled { server.close() }

        let turnEnded = Waiter<Void>()
        let state = TurnState()
        server.onNotification { method, params in
            if let thread = params["threadId"] as? String, thread != state.threadID { return }
            switch method {
            case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
                if let delta = params["delta"] as? String, !delta.isEmpty {
                    job.appendThinking(delta)
                }
            case "item/reasoning/summaryPartAdded":
                // Each part of the summary is a paragraph of its own.
                job.breakThinking()
            case "item/started":
                let item = params["item"] as? [String: Any] ?? [:]
                let id = item["id"] as? String ?? ""
                switch item["type"] as? String {
                case "reasoning":
                    job.breakThinking()
                    job.setStatus("thinking")
                case "agentMessage":
                    // A note on what it is about to do ("I'll check the prices") belongs with the thinking.
                    if item["phase"] as? String == "commentary" {
                        state.markCommentary(id)
                        job.breakThinking()
                        job.setStatus("thinking")
                    } else {
                        job.setStatus(nil)
                    }
                case "webSearch":
                    job.setStatus("search")
                case "userMessage", nil:
                    break
                default:
                    job.setStatus("working")
                }
            case "item/completed":
                let item = params["item"] as? [String: Any] ?? [:]
                if item["type"] as? String == "webSearch" {
                    let action = item["action"] as? [String: Any]
                    var queries = (action?["queries"] as? [String] ?? []).filter { !$0.isEmpty }
                    if queries.isEmpty, let query = (action?["query"] as? String) ?? (item["query"] as? String), !query.isEmpty {
                        queries = [query]
                    }
                    if let url = action?["url"] as? String, !url.isEmpty { queries.append(url) }
                    if !queries.isEmpty {
                        job.breakThinking()
                        job.appendThinking(queries.map { "🔍 " + $0 }.joined(separator: "\n"))
                        job.breakThinking()
                    }
                    job.setStatus("thinking")
                }
            case "item/agentMessage/delta":
                if let delta = params["delta"] as? String, !delta.isEmpty, state.isCommentary(params["itemId"] as? String) {
                    job.appendThinking(delta)
                } else if let delta = params["delta"] as? String, !delta.isEmpty {
                    state.said()
                    job.append(delta)
                }
            case "error":
                if params["willRetry"] as? Bool != true, let error = params["error"] as? [String: Any],
                   let message = error["message"] as? String {
                    state.failed(message)
                }
            case "turn/completed":
                let turn = params["turn"] as? [String: Any] ?? [:]
                switch turn["status"] as? String {
                case "failed":
                    let message = (turn["error"] as? [String: Any])?["message"] as? String
                    turnEnded.resolve(.failure(AIRunnerError(message ?? state.lastError ?? "Codex could not answer.")))
                case "interrupted":
                    turnEnded.resolve(.success(()))
                default:
                    if !state.hasSaid, let error = state.lastError {
                        turnEnded.resolve(.failure(AIRunnerError(error)))
                    } else {
                        turnEnded.resolve(.success(()))
                    }
                }
            case "ended":
                turnEnded.resolve(.failure(AIRunnerError(server.lastErrors.isEmpty ? "Codex ended without an answer." : server.lastErrors)))
            default:
                break
            }
        }

        try await server.connect()
        guard try await server.account().signedIn else {
            throw AIRunnerError("ChatGPT isn’t signed in. Sign in under Nimb Settings › AI.")
        }
        // Answering in words only: nothing it runs may write, nothing is asked, the thread not kept.
        var thread: [String: Any] = ["approvalPolicy": "never", "sandbox": "read-only", "ephemeral": true, "serviceName": "safari_plus"]
        let model = request.model.trimmingCharacters(in: .whitespaces)
        if !model.isEmpty { thread["model"] = model }
        if !request.system.isEmpty { thread["developerInstructions"] = request.system }
        let started = try await server.request("thread/start", thread)
        guard let threadID = (started["thread"] as? [String: Any])?["id"] as? String else {
            throw AIRunnerError("Codex started no thread.")
        }
        state.threadID = threadID

        // Pictures go to Codex as files of its own, removed when the turn ends.
        var input: [[String: Any]] = [["type": "text", "text": request.prompt]]
        let imageFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NimbChatImages", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: imageFolder) }
        if let images = request.images, !images.isEmpty {
            try FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
            for (index, image) in images.prefix(8).enumerated() {
                let ext = URL(fileURLWithPath: image.name).pathExtension.lowercased()
                let name = "\(index + 1).\(AIImageInput.fileExtensions.contains(ext) ? ext : "png")"
                let file = imageFolder.appendingPathComponent(name)
                try image.data.write(to: file, options: .atomic)
                input.append(["type": "localImage", "path": file.path])
            }
        }
        var turn: [String: Any] = ["threadId": threadID, "input": input]
        if let effort = request.effort, !effort.isEmpty { turn["effort"] = effort }
        // The fullest reasoning summary Codex gives: the chat shows it as the answer is thought out.
        turn["summary"] = "detailed"
        _ = try await server.request("turn/start", turn)
        do {
            try await turnEnded.wait(timeout: 1800)
        } catch where job.isDone {
            // Cancelled: the server was closed under it.
        }
    }
}

/// What a Codex turn has said so far.
private final class TurnState: @unchecked Sendable {
    private let lock = NSLock()
    private var _threadID: String?
    private var _said = false
    private var _lastError: String?
    private var _commentary: Set<String> = []

    var threadID: String? {
        get { lock.withLock { _threadID } }
        set { lock.withLock { _threadID = newValue } }
    }

    var hasSaid: Bool { lock.withLock { _said } }
    var lastError: String? { lock.withLock { _lastError } }
    func said() { lock.withLock { _said = true } }
    /// True from the second part of a reasoning summary on.
    func markCommentary(_ id: String) { lock.withLock { _ = _commentary.insert(id) } }
    func isCommentary(_ id: String?) -> Bool { lock.withLock { id.map(_commentary.contains) ?? false } }
    func failed(_ message: String) { lock.withLock { _lastError = message } }
}

/// The last lines a program printed, for its error message.
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.withLock {
            lines.append(line)
            if lines.count > 20 { lines.removeFirst() }
        }
    }

    var tail: String { lock.withLock { lines.suffix(3).joined(separator: "\n") } }
}
