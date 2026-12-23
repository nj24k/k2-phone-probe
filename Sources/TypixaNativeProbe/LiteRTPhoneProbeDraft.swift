// Isolated diagnostic harness, not compiled or installed. Target LiteRTLM 0.20.1.
// No production app change, no network, no tools, no user conversations.
import Foundation
import CryptoKit
import LiteRTLM

struct LiteRTProbeDialogue: Decodable {
    let id: String
    let turns: [[String]] // [fictional user text, scoring rubric]
}
struct LiteRTProbeRecord: Codable {
    let dialogue: String
    let turn: Int
    let user: String
    let rubric: String
    let visibleReply: String?
    let error: String?
    let elapsedSeconds: Double
    let contextTokenCount: Int?
    let backend: String
    let modelSHA256: String
    let modelBytes: UInt64
    let operatingSystem: String
    let physicalMemoryBytes: UInt64
    let seed: Int
}
enum LiteRTProbeError: Error { case incorrectModel, invalidFixture, emptyReply }
enum LiteRTPhoneProbeDraft {
    static let expectedSHA = "5fe10535721076d52470ace26f54952b1648fbbaf5e56f707e5432a74dc5bd1d"
    static let expectedBytes: UInt64 = 3_486_040_064

    static func verifyModel(_ path: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: path)
        defer { try? fh.close() }
        var count: UInt64 = 0
        var hash = SHA256()
        while let data = try fh.read(upToCount: 1_048_576), !data.isEmpty {
            count += UInt64(data.count)
            hash.update(data: data)
        }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == expectedSHA, count == expectedBytes else { throw LiteRTProbeError.incorrectModel }
        return actual
    }

    /// Caller chooses diagnostic CPU or GPU backend explicitly; never claim parity between them.
    /// Use bundled fictional fixtures, no actual customer conversations.
    static func run(model: URL, fixtures: URL, systemPrompt: URL, cacheDirectory: URL,
                    results: URL, backend: Backend, seed: Int = 42) async throws {
        let sha = try verifyModel(model)
        let cases = try JSONDecoder().decode([LiteRTProbeDialogue].self, from: Data(contentsOf: fixtures))
        let system = try String(contentsOf: systemPrompt, encoding: .utf8)
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let config = try EngineConfig(modelPath: model.path, backend: backend,
                                      visionBackend: nil, audioBackend: nil, maxNumTokens: 1024,
                                      cacheDir: cacheDirectory.path)
        let engine = Engine(engineConfig: config)
        try await engine.initialize()
        let sampler = try SamplerConfig(topK: 64, topP: 0.95, temperature: 1.0, seed: seed)
        let encoder = JSONEncoder()
        let fm = FileManager.default
        if !fm.fileExists(atPath: results.path) { _ = fm.createFile(atPath: results.path, contents: nil) }
        let fh = try FileHandle(forWritingTo: results)
        defer { try? fh.close() }
        try fh.seekToEnd()
        for fixture in cases {
            // A fresh native conversation for each dialogue. Only prior real model replies
            // within this one conversation enter its context, not a quoted transcript.
            let cc = ConversationConfig(systemMessage: Message(system, role: .system),
                                        initialMessages: [], tools: [], samplerConfig: sampler,
                                        thinkingConfig: ThinkingConfig(enableThinking: false),
                                        automaticToolCalling: false)
            let conversation = try await engine.createConversation(with: cc)
            for (index, turn) in fixture.turns.enumerated() {
                guard turn.count == 2 else { throw LiteRTProbeError.invalidFixture }
                let start = Date()
                var text: String?
                var failure: String?
                do {
                    let response = try await conversation.sendMessage(
                        Message(turn[0], role: .user), maxOutputTokens: 150)
                    // Do not export internal reasoning channels or tool calls.
                    let visible = response.toString
                    if visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw LiteRTProbeError.emptyReply
                    }
                    text = visible
                } catch {
                    failure = String(describing: error)
                }
                let record = LiteRTProbeRecord(
                    dialogue: fixture.id, turn: index, user: turn[0], rubric: turn[1],
                    visibleReply: text, error: failure, elapsedSeconds: Date().timeIntervalSince(start),
                    contextTokenCount: try? conversation.getTokenCount(), backend: backend.rawValue,
                    modelSHA256: sha, modelBytes: expectedBytes,
                    operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
                    physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory, seed: seed)
                var encoded = try encoder.encode(record)
                encoded.append(0x0A)
                try fh.write(contentsOf: encoded)
                try fh.synchronize()
                // A failed call invalidates this conversation trajectory; don't pretend later turns are normal.
                if failure != nil { break }
            }
        }
    }
}
