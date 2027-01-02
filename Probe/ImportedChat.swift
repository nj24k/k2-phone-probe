import Foundation

struct CandidateGPTProfile: Sendable {
    let name: String
    let modelID: String
    let bytes: UInt64
    let sha256: String

    private static let supported = [
        Self(name: "Qwen 2B · Q6", modelID: "qwen35-2b-q6", bytes: 1_700_990_048,
             sha256: "10de944d266877d80281f480b581dc1b9b8d2e72102e4e7e4b30a33f8d07c2de"),
        Self(name: "Typixa Mini · Q4", modelID: "typixa-mini-2b-direct-q4", bytes: 1_285_213_216,
             sha256: "8ed98873d7ef9531af876987793d8eab0294671cbc9168ceee51911a1df1439c"),
        Self(name: "Typixa One Core · Q4", modelID: "typixa-one-core-r1-q4", bytes: 1285213152,
             sha256: "765632f22c693fed427ac09874635584bcfc7c1a13b4121e2e6134cf1ca9fa0f"),
    ]

    static func select(_ manifest: CandidateManifest) -> Self? {
        supported.first { $0.modelID == manifest.modelID && $0.bytes == manifest.bytes && $0.sha256 == manifest.sha256 }
    }
}

struct ImportedTurn: Identifiable, Sendable {
    let id = UUID()
    let user: Bool
    let text: String
}

enum ImportedPrompt {
    static let context = 1024
    static let replyBudget = 192

    static func render(history: [ImportedTurn], message: String) -> String {
        func literal(_ input: String) -> String {
            input.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "<|", with: "< |")
                .replacingOccurrences(of: "<think>", with: "< think>")
                .replacingOccurrences(of: "</think>", with: "</ think>")
        }

        let prior = history.map {
            "<|im_start|>\($0.user ? "user" : "assistant")\n\(literal($0.text))<|im_end|>\n"
        }.joined()
        return prior + "<|im_start|>user\n\(literal(message))<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    // Ignore incomplete UTF-8 and omit tagged reasoning from final-answer text.
    static func visible(_ bytes: Data, final: Bool = false) -> String? {
        guard var text = String(data: bytes, encoding: .utf8) ?? (final ? String(decoding: bytes, as: UTF8.self) : nil)
        else { return nil }

        var display = ""
        while let open = text.range(of: "<think>") {
            display += text[..<open.lowerBound]
            text = String(text[open.upperBound...])
            guard let close = text.range(of: "</think>") else { return display }
            text = String(text[close.upperBound...])
        }
        if let unexpectedClose = text.range(of: "</think>") {
            text = String(text[unexpectedClose.upperBound...])
        }
        let opener = "<think>"
        for length in (1..<opener.count).reversed() where text.hasSuffix(opener.prefix(length)) {
            text.removeLast(length)
            break
        }
        return display + text
    }
}

#if os(iOS)
import SwiftUI
import UIKit
import llama

private struct ImportedResult: Sendable {
    let text: String
    let promptTokens: Int
    let outputTokens: Int
    let firstAnswerTokenSeconds: Double?
    let replyReadySeconds: Double
    let decodeTokensPerSecond: Double
    let peakFootprint: UInt64
    let temperatureState: String
    let reachedBudget: Bool
}

final class ImportedEngine: @unchecked Sendable {
    private let directory: URL
    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var sampledPeak: UInt64 = 0
    private static let reserve = UInt64(256) * 1_048_576

    private init(directory: URL) {
        self.directory = directory
    }

    deinit {
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
        try? FileManager.default.removeItem(at: directory)
    }

    static func load(_ manifest: CandidateManifest, file: URL,
                     progress: @Sendable (UInt64) -> Void) throws -> ImportedEngine {
#if targetEnvironment(simulator)
        throw CandidateError("Generation measurements require a physical iPhone.")
#else
        guard CandidateGPTProfile.select(manifest) != nil else {
            throw CandidateError("This candidate has no verified inference profile.")
        }

        let temporary = FileManager.default.temporaryDirectory
        let estimate = manifest.bytes + Self.reserve * 2
        try requireLoadHeadroom(estimate)
        if let available = try? temporary.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
           available >= 0, UInt64(available) < manifest.bytes + 64 * 1_048_576 {
            throw CandidateError("Free local storage for a temporary model copy and try again.")
        }
        let directory = temporary.appendingPathComponent("candidate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        let engine = ImportedEngine(directory: directory)
        let stage = directory.appendingPathComponent("model.gguf")
        guard FileManager.default.createFile(atPath: stage.path, contents: nil,
                                              attributes: [.protectionKey: FileProtectionType.complete]) else {
            throw CandidateError("Couldn’t allocate temporary storage for the candidate.")
        }

        do {
            let output = try FileHandle(forWritingTo: stage)
            defer { try? output.close() }
            try manifest.verify(file, copyingTo: output, progress: progress)
            try output.synchronize()
        }
        try Task.checkCancellation()

        try requireLoadHeadroom(estimate)

        llama_backend_init()
        var parameters = llama_model_default_params()
        parameters.n_gpu_layers = 99
        engine.model = stage.withUnsafeFileSystemRepresentation { llama_model_load_from_file($0, parameters) }
        guard let model = engine.model else {
            throw CandidateError("The bundled runtime could not load this candidate.")
        }
        try Task.checkCancellation()

        var settings = llama_context_default_params()
        settings.n_ctx = UInt32(ImportedPrompt.context)
        settings.n_batch = 64
        settings.n_ubatch = 32
        settings.n_threads = 4
        settings.n_threads_batch = 4
        engine.context = llama_init_from_model(model, settings)
        guard engine.context != nil else {
            throw CandidateError("Couldn’t create a context within the current device budget.")
        }
        try engine.sample()
        return engine
#endif
    }

    fileprivate func reply(history: [ImportedTurn], message: String) throws -> ImportedResult {
        guard let model, let context, let vocab = llama_model_get_vocab(model) else {
            throw CandidateError("Load this candidate before sending a message.")
        }

        var prior = Array(history.suffix(12))
        var tokens = [llama_token](repeating: 0, count: ImportedPrompt.context - ImportedPrompt.replyBudget)
        func tokenize() -> Int32 {
            let prompt = ImportedPrompt.render(history: prior, message: message)
            return tokens.withUnsafeMutableBufferPointer { buffer in
                prompt.withCString {
                    llama_tokenize(vocab, $0, Int32(prompt.utf8.count), buffer.baseAddress, Int32(buffer.count), false, true)
                }
            }
        }

        var count = tokenize()
        while count < 0 && !prior.isEmpty {
            prior.removeFirst()
            while prior.first?.user == false { prior.removeFirst() }
            count = tokenize()
        }
        guard count > 0 else {
            throw CandidateError("This message exceeds the context budget. Send a shorter message.")
        }

        llama_memory_clear(llama_get_memory(context), true)
        let started = ProcessInfo.processInfo.systemUptime
        var position = 0
        while position < Int(count) {
            try sample()
            let chunk = min(64, Int(count) - position)
            let status = tokens.withUnsafeMutableBufferPointer {
                llama_decode(context, llama_batch_get_one($0.baseAddress! + position, Int32(chunk)))
            }
            guard status == 0 else { throw CandidateError("Prompt evaluation stopped (\(status)).") }
            position += chunk
        }

        guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            throw CandidateError("Couldn’t create the model sampler.")
        }
        defer { llama_sampler_free(sampler) }
        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(20))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_p(0.80, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(0.7))
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(42))
        let decodeStarted = ProcessInfo.processInfo.systemUptime
        var firstAnswerToken: Double?
        var lastClosingTagCount = 0
        var raw = Data()
        var outputTokens = 0
        for index in 0..<ImportedPrompt.replyBudget {
            if index.isMultiple(of: 8) { try sample() }
            try Task.checkCancellation()
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) { break }
            var piece = [Int8](repeating: 0, count: 1024)
            let length = piece.withUnsafeMutableBufferPointer {
                llama_token_to_piece(vocab, token, $0.baseAddress, Int32($0.count), 0, false)
            }
            guard length >= 0 else { throw CandidateError("The runtime returned an overlong token piece.") }
            piece.withUnsafeBytes { raw.append(contentsOf: $0.prefix(Int(length))) }
            if let decoded = String(data: raw, encoding: .utf8) {
                let closingTagCount = decoded.components(separatedBy: "</think>").count - 1
                if closingTagCount != lastClosingTagCount {
                    lastClosingTagCount = closingTagCount
                    firstAnswerToken = nil
                }
                if firstAnswerToken == nil,
                   let next = ImportedPrompt.visible(raw)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !next.isEmpty {
                    firstAnswerToken = ProcessInfo.processInfo.systemUptime - started
                }
            }
            outputTokens += 1
            let status = llama_decode(context, llama_batch_get_one(&token, 1))
            guard status == 0 else { throw CandidateError("Generation stopped (\(status)).") }
        }
        try sample()
        let duration = max(0.001, ProcessInfo.processInfo.systemUptime - decodeStarted)
        let answer = ImportedPrompt.visible(raw, final: true)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !answer.isEmpty else { throw CandidateError("The candidate produced no visible reply.") }
        let thermal = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }

        return ImportedResult(text: answer, promptTokens: Int(count), outputTokens: outputTokens,
                              firstAnswerTokenSeconds: firstAnswerToken,
                              replyReadySeconds: ProcessInfo.processInfo.systemUptime - started,
                              decodeTokensPerSecond: Double(outputTokens) / duration,
                              peakFootprint: sampledPeak, temperatureState: thermal,
                              reachedBudget: outputTokens == ImportedPrompt.replyBudget)
    }

    private static func requireLoadHeadroom(_ bytes: UInt64) throws {
        guard probeMemory().headroomBytes >= bytes else {
            throw CandidateError("Available process memory is below the conservative loading estimate. Try the smaller Q4 candidate.")
        }
    }

    private func sample() throws {
        try Task.checkCancellation()
        let reading = probeMemory()
        sampledPeak = max(sampledPeak, reading.footprintBytes)
        guard reading.headroomBytes >= Self.reserve else {
            throw CandidateError("This phone reached the memory reserve. Unload the model and try the smaller candidate.")
        }
        guard ProcessInfo.processInfo.thermalState != .critical else {
            throw CandidateError("The device reached a critical thermal state. Let it cool before retrying.")
        }
    }
}

struct ImportedChatView: View {
    let manifest: CandidateManifest
    let profile: CandidateGPTProfile
    let file: URL
    @Environment(\.scenePhase) private var scenePhase
    @State private var engine: ImportedEngine?
    @State private var task: Task<Void, Never>?
    @State private var messages: [ImportedTurn] = []
    @State private var text = ""
    @State private var issue: String?
    @State private var operation: UUID?
    @State private var transferred: UInt64 = 0
    @State private var loadSeconds: Double?
    @State private var metrics: ImportedResult?
    @State private var showMetrics = false

    var body: some View {
        Group {
            if engine != nil {
                chat
            } else {
                Form {
                    Section {
                        Text("Try this candidate offline. This chat stays in the current session.")
                        Button("Load \(profile.name)", action: load)
                            .disabled(task != nil)
                        if task != nil {
                            ProgressView("Checking and staging file…", value: Double(transferred), total: Double(manifest.bytes))
                            Button("Cancel", action: cancel)
                        }
                        if let issue {
                            Label(issue, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("The original GGUF stays in Files. The temporary copy is released when the model unloads.")
                    }
                }
            }
        }
        .navigationTitle(profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if engine != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Chat options", systemImage: "ellipsis.circle") {
                        Button("Measurements", systemImage: "gauge.with.dots.needle.33percent", action: { showMetrics = true })
                        Button("New conversation", systemImage: "plus.bubble") { clearConversation() }
                            .disabled(task != nil)
                        Button("Unload model", systemImage: "eject", action: unload)
                    }
                }
            }
        }
        .sheet(isPresented: $showMetrics) { measurementSheet }
        .onDisappear(perform: unload)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                unload()
                issue = "Model unloaded in the background. Load it again to continue."
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            unload()
            issue = "The device requested memory. The candidate was unloaded."
        }
    }

    private var chat: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if messages.isEmpty {
                        Text("Start a conversation")
                            .font(.headline)
                        Text("The candidate uses up to \(ImportedPrompt.context) tokens of context and generates up to \(ImportedPrompt.replyBudget) tokens per reply.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(messages) { turn in
                        chatBubble(turn.text, user: turn.user)
                    }
                    if task != nil {
                        ProgressView("Generating…")
                    }
                    Color.clear.frame(height: 1).id("latest")
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in reader.scrollTo("latest", anchor: .bottom) }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    if let issue {
                        Text(issue).font(.footnote).foregroundStyle(.secondary)
                    }
                    HStack(alignment: .bottom) {
                        TextField("Message", text: $text, axis: .vertical)
                            .lineLimit(1...4)
                            .textFieldStyle(.roundedBorder)
                        if task != nil {
                            Button("Stop", action: cancel)
                        } else {
                            Button("Send", action: send)
                                .buttonStyle(.borderedProminent)
                                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                .padding()
                .background(.regularMaterial)
            }
        }
    }

    private var measurementSheet: some View {
        NavigationStack {
            Form {
                Section("Device run") {
                    if let loadSeconds {
                        LabeledContent("Stage and load", value: String(format: "%.1f s", loadSeconds))
                    }
                    if let metrics {
                        LabeledContent("Prompt", value: "\(metrics.promptTokens) tokens")
                        LabeledContent("Generated", value: "\(metrics.outputTokens) tokens")
                        if let first = metrics.firstAnswerTokenSeconds {
                            LabeledContent("First answer token", value: String(format: "%.0f ms", first * 1_000))
                        }
                        LabeledContent("Reply ready", value: String(format: "%.1f s", metrics.replyReadySeconds))
                        LabeledContent("Decode speed", value: String(format: "%.1f tok/s", metrics.decodeTokensPerSecond))
                        LabeledContent("Highest sampled footprint", value: String(format: "%.0f MiB", Double(metrics.peakFootprint) / 1_048_576))
                        LabeledContent("Thermal state", value: metrics.temperatureState)
                        if metrics.reachedBudget { Text("Reply reached the generation limit.") }
                    } else {
                        Text("Send a message to measure generation.")
                    }
                }
            }
            .navigationTitle("Measurements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showMetrics = false } } }
        }
    }

    private func chatBubble(_ content: String, user: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(user ? "You" : profile.name)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(content)
                .textSelection(.enabled)
        }
        .padding(12)
        .background(user ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
        .accessibilityElement(children: .combine)
    }

    private func load() {
        guard task == nil else { return }
        issue = nil
        transferred = 0
        let began = ProcessInfo.processInfo.systemUptime
        let id = UUID()
        operation = id
        let worker = Task.detached(priority: .userInitiated) {
            try ImportedEngine.load(manifest, file: file) { offset in
                if offset % (64 * 1_048_576) < 1_048_576 || offset == manifest.bytes {
                    Task { @MainActor in
                        if operation == id { transferred = max(transferred, offset) }
                    }
                }
            }
        }
        task = Task { @MainActor in
            defer { task = nil; operation = nil }
            do {
                let loaded = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                engine = loaded
                loadSeconds = ProcessInfo.processInfo.systemUptime - began
            } catch is CancellationError {
                if issue == nil { issue = "Loading stopped." }
            } catch {
                issue = error is CandidateError ? error.localizedDescription : "Couldn’t stage the candidate. Check free storage and select the local file again."
            }
        }
    }

    private func send() {
        guard let engine, task == nil else { return }
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, message.utf8.count <= 8_192 else {
            issue = "Send a shorter message."
            return
        }
        let history = messages
        text = ""
        issue = nil
        messages.append(ImportedTurn(user: true, text: message))
        let worker = Task.detached(priority: .userInitiated) {
            try engine.reply(history: history, message: message)
        }
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let response = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                messages.append(ImportedTurn(user: false, text: response.text))
                if messages.count > 60 { messages.removeFirst(messages.count - 60) }
                metrics = response
            } catch {
                if messages.last?.user == true { messages.removeLast() }
                text = message
                if error is CancellationError {
                    if issue == nil { issue = "Generation stopped." }
                } else {
                    issue = error.localizedDescription
                }
            }
        }
    }

    private func clearConversation() {
        messages = []
        text = ""
        metrics = nil
        issue = nil
    }

    private func cancel() {
        task?.cancel()
        operation = nil
    }

    private func unload() {
        cancel()
        engine = nil
    }
}
#endif
