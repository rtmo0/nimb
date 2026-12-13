//
//  MediaService.swift
//  MediaService
//

import Foundation
import SafariPlusCore

final class MediaService: NSObject, MediaServiceProtocol {
    private let queue = MediaQueue.shared
    private let encoder = JSONEncoder()

    func enqueue(_ request: Data, reply: @escaping (String) -> Void) {
        guard let decoded = try? JSONDecoder().decode(MediaDownloadRequest.self, from: request),
              MediaDownloadLink.isDownloadablePage(decoded.url) else {
            reply("")
            return
        }
        Task { reply(await queue.enqueue(decoded)) }
    }

    func snapshot(_ reply: @escaping (Data) -> Void) {
        Task { [encoder] in
            let snapshot = await queue.snapshot()
            reply((try? encoder.encode(snapshot)) ?? Data())
        }
    }

    func cancel(_ jobID: String) { Task { await queue.cancel(jobID) } }
    func retry(_ jobID: String) { Task { await queue.retry(jobID) } }
    func remove(_ jobID: String) { Task { await queue.remove(jobID) } }
    func clearFinished() { Task { await queue.clearFinished() } }

    func reveal(_ jobID: String) {
        Task {
            guard let path = await queue.outputPath(of: jobID),
                  FileManager.default.fileExists(atPath: path) else { return }
            _ = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-R", path],
                                             environment: ProcessInfo.processInfo.environment)
        }
    }

    func updateTools(_ reply: @escaping (String?) -> Void) {
        Task {
            do {
                try await MediaTools.shared.install(force: true)
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }

    // MARK: Video transcripts

    func videoTranscript(_ pageURL: String, reply: @escaping (Data) -> Void) {
        Task { [encoder] in reply((try? encoder.encode(await VideoTranscriber.transcript(for: pageURL))) ?? Data()) }
    }

    // MARK: AI by subscription

    func aiStatus(_ reply: @escaping (Data) -> Void) {
        Task { [encoder] in reply((try? encoder.encode(await AIRunner.shared.status())) ?? Data()) }
    }

    func aiSignIn(_ program: String, reply: @escaping (String?) -> Void) {
        guard let program = AISubscriptionProgram(rawValue: program) else { reply("Unknown program."); return }
        Task {
            do {
                try await AIRunner.shared.signIn(program)
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }

    func aiSignOut(_ program: String, reply: @escaping (String?) -> Void) {
        guard let program = AISubscriptionProgram(rawValue: program) else { reply("Unknown program."); return }
        Task {
            do {
                try await AIRunner.shared.signOut(program)
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }

    func aiModels(_ program: String, reply: @escaping (Data) -> Void) {
        guard let program = AISubscriptionProgram(rawValue: program) else { reply(Data()); return }
        Task { [encoder] in reply((try? encoder.encode(await AIRunner.shared.models(program))) ?? Data()) }
    }

    func aiStart(_ request: Data, reply: @escaping (String) -> Void) {
        guard let decoded = try? JSONDecoder().decode(AISubscriptionRequest.self, from: request) else { reply(""); return }
        Task { reply(await AIRunner.shared.start(decoded)) }
    }

    func aiPoll(_ id: String, reply: @escaping (Data) -> Void) {
        Task { [encoder] in reply((try? encoder.encode(await AIRunner.shared.poll(id))) ?? Data()) }
    }

    func aiCancel(_ id: String) {
        Task { await AIRunner.shared.cancel(id) }
    }
}
