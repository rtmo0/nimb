//
//  AssistantHandoff.swift
//  SafariPlusCore
//
//  Carries a page from Safari to the app's AI assistant. The extension writes
//  the page's text into the app group container and opens
//  safariplus://assistant?request=<id>; the app reads the file once and
//  deletes it. Page text can be far larger than a URL may hold.
//

import Foundation

public struct AssistantPageContext: Codable, Sendable, Equatable {
    public var title: String
    public var url: String
    public var text: String
    public var selection: String
    /// What the user asked for in the popup; empty means a summary.
    public var request: String

    public init(title: String, url: String, text: String, selection: String = "", request: String = "") {
        self.title = title
        self.url = url
        self.text = text
        self.selection = selection
        self.request = request
    }
}

public enum AssistantHandoff {
    public static let host = "assistant"
    /// Generous: a long article is about 100 000 characters.
    public static let maxTextLength = 600_000

    private static var folder: URL? {
        GroupIdentifier.shared.sharedContainerURL?.appendingPathComponent("AssistantRequests", isDirectory: true)
    }

    /// Saves the page and returns the link that opens it in Safari+.
    public static func save(_ context: AssistantPageContext) throws -> URL {
        guard let folder else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        removeStale(in: folder)
        let id = UUID().uuidString
        let data = try JSONEncoder().encode(context)
        try data.write(to: folder.appendingPathComponent("\(id).json"), options: .atomic)
        var components = URLComponents()
        components.scheme = "safariplus"
        components.host = host
        components.queryItems = [URLQueryItem(name: "request", value: id)]
        guard let url = components.url else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    /// Reads and deletes the page a link points to.
    public static func take(from url: URL) -> AssistantPageContext? {
        guard url.scheme?.lowercased() == "safariplus", url.host == host,
              let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "request" })?.value,
              UUID(uuidString: id) != nil,
              let file = folder?.appendingPathComponent("\(id).json"),
              let data = try? Data(contentsOf: file) else { return nil }
        try? FileManager.default.removeItem(at: file)
        return try? JSONDecoder().decode(AssistantPageContext.self, from: data)
    }

    public static func isAssistantLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "safariplus" && url.host == host
    }

    /// Requests the app never opened (it was not running, the link failed) go after an hour.
    private static func removeStale(in folder: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for file in files {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, date < cutoff { try? fm.removeItem(at: file) }
        }
    }
}
