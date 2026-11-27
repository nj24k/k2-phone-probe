import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import llama

struct QwenProbeView: View {
    @State private var prompt = "i got practice at 430 and it takes 25 mins to walk there. when shud i leave to be 5 mins early?"
    @State private var choosing = false
    @State private var busy = false
    @State private var report = ""

    var body: some View {
        Form {
            Section("Offline chat test") {
                Text("Select the exact Qwen3.5-4B Q4_K_M model from On My iPhone. This test does not send your prompt anywhere.")
                    .font(.footnote)
                TextField("Prompt", text: $prompt, axis: .vertical)
                    .disabled(busy)
                Button("Pick model and run") { choosing = true }
                    .disabled(busy || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if busy { ProgressView("Verifying model and generating locally…") }
            }
            if !report.isEmpty {
                Section("Result") {
                    Text(report).textSelection(.enabled)
                    ShareLink(item: report) { Label("Share result", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .navigationTitle("Qwen 4B Offline")
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
            switch result {
            case .failure: report = "Could not open that local file."
            case .success(let url):
                let question = prompt
                busy = true
                report = ""
                Task {
                    report = await Task.detached(priority: .userInitiated) {
                        qwenRun(url, question)
                    }.value
                    busy = false
                }
            }
        }
    }
}

private let modelHash = "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4"
private let mibUnit: UInt64 = 1_048_576
private func tick() -> Double { ProcessInfo.processInfo.systemUptime }

private func qwenRun(_ url: URL, _ user: String) -> String {
#if targetEnvironment(simulator)
    return "Run this offline test on a real iPhone, not the simulator."
#else
    let user = user.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !user.isEmpty, user.utf8.count <= 1200, !user.contains("<|"), !user.contains("\0") else {
        return "Use a short plain-text prompt (up to 1,200 UTF-8 bytes)."
    }
    guard url.isFileURL, url.pathExtension.lowercased() == "gguf" else {
        return "Select the Qwen3.5-4B-Q4_K_M.gguf file."
    }
    let granted = url.startAccessingSecurityScopedResource()
    defer { if granted { url.stopAccessingSecurityScopedResource() } }
    guard let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey, .fileSizeKey]),
          file.isRegularFile == true, file.isUbiquitousItem != true,
          let size = file.fileSize, (2_700_000_000...2_800_000_000).contains(size) else {
        return "Pick the complete 2.74 GB GGUF saved under Files → On My iPhone."
    }
    guard let handle = try? FileHandle(forReadingFrom: url) else { return "Could not read the model." }
    var sha = SHA256()
    let hashStart = tick()
    defer { try? handle.close() }
    do {
        var remaining = size
        while remaining > 0 {
            if tick() - hashStart > 90 { return "Model verification timed out." }
            let consumed = try autoreleasepool {
                let bytes = try handle.read(upToCount: min(remaining, Int(mibUnit))) ?? Data()
                sha.update(data: bytes)
                return bytes.count
            }
            guard consumed > 0 else { return "The selected model file is incomplete." }
            remaining -= consumed
        }
        try handle.close()
    } catch { return "Could not verify the model file." }
    let digest = sha.finalize().map { String(format: "%02x", Int($0)) }.joined()
    guard digest == modelHash else { return "This file does not match the published model checksum." }
    let before = probeMemory()
    guard before.headroomBytes >= 2_950 * mibUnit else {
        return "iOS reports too little app memory headroom for this test. The model was not loaded."
    }

    let start = tick()
    let system = "You are a concise offline chat assistant. Use context to understand clear typos and slang. Ask only when ambiguity changes the answer. Be natural without imitating spelling or pretending to know private facts."
    let formatted = "<|im_start|>system\n" + system + "<|im_end|>\n<|im_start|>user\n" + user +
        "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    llama_backend_init()
    defer { llama_backend_free() }
    var mp = llama_model_default_params()
    mp.n_gpu_layers = 999
    mp.use_mmap = true
    guard let model = url.withUnsafeFileSystemRepresentation({ path in
        llama_model_load_from_file(path, mp)
    }) else { return "The local model could not load. No reply was generated." }
    defer { llama_model_free(model) }
    var after = probeMemory()
    var peak = max(before.footprintBytes, after.footprintBytes)
    var headroom = min(before.headroomBytes, after.headroomBytes)
    func sample() -> Bool {
        after = probeMemory()
        peak = max(peak, after.footprintBytes)
        headroom = min(headroom, after.headroomBytes)
        return after.headroomBytes >= 256 * mibUnit && tick() - start < 60
    }
    guard sample() else { return "Stopped after load because of low memory or the time limit." }

    var params = llama_context_default_params()
    params.n_ctx = 512
    params.n_batch = 384
    params.n_ubatch = 64
    params.n_threads = 4
    params.n_threads_batch = 4
    guard let ctx = llama_init_from_model(model, params) else {
        return "The model loaded, but the local context couldn’t start."
    }
    defer { llama_free(ctx) }
    guard let vocab = llama_model_get_vocab(model), let sampler = llama_sampler_init_greedy() else {
        return "The tokenizer or sampler failed to start."
    }
    defer { llama_sampler_free(sampler) }
    let loadTime = tick() - start
    var input = [llama_token](repeating: 0, count: 384)
    let n = input.withUnsafeMutableBufferPointer { buf in
        formatted.withCString { text in
            llama_tokenize(vocab, text, Int32(formatted.utf8.count), buf.baseAddress, Int32(buf.count), false, true)
        }
    }
    guard n > 0, n <= 384 else { return "Prompt exceeded the token limit." }
    let promptStart = tick()
    let rc = input.withUnsafeMutableBufferPointer { buf in
        llama_decode(ctx, llama_batch_get_one(buf.baseAddress, n))
    }
    guard rc == 0 else { return "Local inference could not process the prompt (\(rc))." }
    var output = Data()
    var first: Double?
    var last = promptStart
    var tokens = 0
    var end = "96-token limit"
    for _ in 0..<96 {
        guard sample() else { end = "memory or time limit"; break }
        var id = llama_sampler_sample(sampler, ctx, -1)
        if llama_vocab_is_eog(vocab, id) { end = "end token"; break }
        var piece = [Int8](repeating: 0, count: 512)
        let count = piece.withUnsafeMutableBufferPointer { buf in
            llama_token_to_piece(vocab, id, buf.baseAddress, Int32(buf.count), 0, false)
        }
        guard count >= 0, count <= 512 else { end = "token decoding error"; break }
        piece.withUnsafeBytes { bytes in output.append(contentsOf: bytes.prefix(Int(count))) }
        last = tick()
        if first == nil { first = last }
        tokens += 1
        if llama_decode(ctx, llama_batch_get_one(&id, 1)) != 0 { end = "local decode error"; break }
    }
    _ = sample()
    guard let first, let answer = String(data: output, encoding: .utf8), !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return "No complete local reply was generated (\(end))."
    }
    let throughput = tokens > 1 && last > first ? String(format: "%.2f", Double(tokens-1)/(last-first)) : "not enough tokens"
    return """
    Qwen3.5-4B Q4_K_M, offline
    \(answer)

    Prompt / generated tokens: \(n) / \(tokens)
    Startup: \(String(format: "%.2f s", loadTime))
    First token after startup: \(String(format: "%.2f s", first-promptStart))
    Decode tokens/s: \(throughput)
    Peak sampled app footprint: \(String(format: "%.1f MiB", Double(peak)/Double(mibUnit)))
    Lowest sampled headroom: \(String(format: "%.1f MiB", Double(headroom)/Double(mibUnit)))
    Stop: \(end)
    """
#endif
}
