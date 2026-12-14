//
//  ProcessRunner.swift
//  MediaService
//

import Foundation

/// A running child process whose output arrives line by line.
final class ProcessHandle: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        if process.isRunning {
            // yt-dlp stops its own ffmpeg children on SIGINT and leaves no stray processes.
            process.interrupt()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [process] in
                if process.isRunning { process.terminate() }
            }
        }
    }
}

enum ProcessRunner {
    struct Result: Sendable {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    /// Runs a tool to completion and returns everything it printed.
    static func run(_ executable: URL, arguments: [String], environment: [String: String]) async throws -> Result {
        let out = LineCollector()
        let err = LineCollector()
        let status = try await stream(
            executable, arguments: arguments, environment: environment, handle: ProcessHandle(),
            onStdout: { out.append($0) },
            onStderr: { err.append($0) }
        )
        return Result(status: status, stdout: out.text, stderr: err.text)
    }

    /// Runs a tool and hands each output line to the callbacks as it arrives.
    static func stream(
        _ executable: URL,
        arguments: [String],
        environment: [String: String],
        currentDirectory: URL? = nil,
        input: Data? = nil,
        handle: ProcessHandle,
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) async throws -> Int32 {
        let process = handle.process
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        // Written from another thread once the process runs: a pipe holds only 64 KB, and a
        // prompt with a page in it is often more.
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice

        let outReader = LineReader(onLine: onStdout)
        let errReader = LineReader(onLine: onStderr)
        // At the end of the output, the handler is taken off: left on, it is called again and again for nothing.
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { outReader.consume(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { errReader.consume(data) }
        }

        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                stdout.fileHandleForReading.readabilityHandler = nil
                stderr.fileHandleForReading.readabilityHandler = nil
                outReader.consume((try? stdout.fileHandleForReading.readToEnd()) ?? Data())
                errReader.consume((try? stderr.fileHandleForReading.readToEnd()) ?? Data())
                outReader.flush()
                errReader.flush()
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try process.run()
                if let stdin, let input {
                    DispatchQueue.global().async {
                        try? stdin.fileHandleForWriting.write(contentsOf: input)
                        try? stdin.fileHandleForWriting.close()
                    }
                }
            } catch {
                stdout.fileHandleForReading.readabilityHandler = nil
                stderr.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Splits a byte stream into UTF-8 lines; yt-dlp ends progress updates with \r or \n.
final class LineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) {
        self.onLine = onLine
    }

    func consume(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let index = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = buffer[buffer.startIndex..<index]
            buffer.removeSubrange(buffer.startIndex...index)
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty { lines.append(line) }
        }
        lock.unlock()
        lines.forEach(onLine)
    }

    func flush() {
        lock.lock()
        let rest = buffer
        buffer.removeAll()
        lock.unlock()
        if let line = String(data: rest, encoding: .utf8), !line.isEmpty { onLine(line) }
    }
}

private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    var text: String {
        lock.withLock { lines.joined(separator: "\n") }
    }
}
