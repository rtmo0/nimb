//
//  HistoryStore.swift
//  Nimb
//
//  Past chats and calls, kept on this Mac only: one JSON file per kind in
//  the app's Application Support folder. Each can be deleted, or all at once.
//

import Foundation

@MainActor
final class HistoryStore<Record: Codable & Identifiable>: ObservableObject where Record.ID == UUID {
    /// Newest first.
    @Published private(set) var records: [Record] = []

    private let file: URL
    private let limit: Int

    init(name: String, limit: Int = 300) {
        let folder = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("Nimb/History", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent("\(name).json")
        self.limit = limit
        if let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder.history.decode([Record].self, from: data) {
            records = saved
        }
    }

    /// Adds the record, or replaces the one with its id, and moves it to the top.
    func save(_ record: Record) {
        records.removeAll { $0.id == record.id }
        records.insert(record, at: 0)
        if records.count > limit { records.removeLast(records.count - limit) }
        write()
    }

    /// Changes a record in place, keeping its place in the list.
    func update(_ id: UUID, _ change: (inout Record) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        change(&records[index])
        write()
    }

    func delete(_ id: UUID) {
        records.removeAll { $0.id == id }
        write()
    }

    func deleteAll() {
        records = []
        try? FileManager.default.removeItem(at: file)
    }

    private func write() {
        guard let data = try? JSONEncoder.history.encode(records) else { return }
        try? data.write(to: file, options: [.atomic, .completeFileProtection])
    }
}

private extension JSONEncoder {
    static var history: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var history: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Chats

struct ChatRecord: Codable, Identifiable, Equatable {
    var id: UUID
    var date: Date
    var provider: String
    var messages: [AIChatMessage]
    /// Names of the files and pages each message carried, by message id.
    var attachmentNames: [UUID: [String]] = [:]
    /// A name the user gave the chat.
    var customTitle: String?

    var title: String {
        if let customTitle, !customTitle.trimmingCharacters(in: .whitespaces).isEmpty { return customTitle }
        let first = messages.first { $0.role == .user }?.text ?? ""
        let line = first.split(whereSeparator: \.isNewline).first.map(String.init) ?? first
        return line.isEmpty ? String(localized: "Chat") : String(line.prefix(80))
    }

    /// True when the title or any message has the text in it.
    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return title.localizedCaseInsensitiveContains(query)
            || messages.contains { $0.text.localizedCaseInsensitiveContains(query) }
    }
}

// MARK: - Calls

struct CallRecord: Codable, Identifiable, Equatable {
    struct Line: Codable, Equatable {
        var isMe: Bool
        var text: String
        var time: Date
        var translation: String?
    }

    var id: UUID
    var startedAt: Date
    var endedAt: Date
    var context: String
    var lines: [Line]
    var hints: [String]
    var summary: String

    var title: String {
        if !context.isEmpty { return String(context.prefix(80)) }
        return startedAt.formatted(date: .abbreviated, time: .shortened)
    }

    var duration: String {
        let seconds = max(0, Int(endedAt.timeIntervalSince(startedAt)))
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }

    var markdown: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        var parts = ["# " + String(localized: "Call \(startedAt.formatted(date: .long, time: .shortened))")]
        if !context.isEmpty { parts.append("_\(context)_") }
        if !summary.isEmpty { parts.append("## " + String(localized: "Summary") + "\n\n" + summary) }
        if !hints.isEmpty { parts.append("## " + String(localized: "Hints") + "\n\n" + hints.joined(separator: "\n\n---\n\n")) }
        let transcript = lines.map { line in
            let who = line.isMe ? String(localized: "Me") : String(localized: "Them")
            var text = "[\(formatter.string(from: line.time))] \(who): \(line.text)"
            if let translation = line.translation, !translation.isEmpty { text += "\n  → \(translation)" }
            return text
        }.joined(separator: "  \n")
        parts.append("## " + String(localized: "Transcript") + "\n\n" + transcript)
        return parts.joined(separator: "\n\n") + "\n"
    }
}
