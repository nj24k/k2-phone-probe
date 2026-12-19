import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import llama

struct ChatMsg: Identifiable, Codable { var id = UUID(); let user: Bool; var text: String }

struct QwenProbeView: View {
    @State private var input = ""
    @State private var choosing = false
    @State private var busy = false
    @State private var loaded = false
    @State private var status = "Loading Typixa…"
    @State private var msgs: [ChatMsg] = []
    @State private var engine = TypixaEngine()
    @FocusState private var inputFocused: Bool

    private var historyURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("typixa-chat-history.json")
    }
    private func loadHistory() {
        if let data = try? Data(contentsOf: historyURL),
           let saved = try? JSONDecoder().decode([ChatMsg].self, from: data) {
            msgs = saved
        }
        input = UserDefaults.standard.string(forKey: "typixa-draft") ?? ""
    }
    private func saveHistory() {
        if let data = try? JSONEncoder().encode(msgs) {
            try? data.write(to: historyURL, options: .atomic)
        }
    }
    private func greetIfNeeded() {
        if msgs.isEmpty {
            msgs = [ChatMsg(user: false, text: "hey im typixa")]
            saveHistory()
        }
    }

    var body: some View {
        VStack {
            if !loaded {
                Form {
                    Section("Typixa v2 live test") {
                        Text(status).font(.footnote)
                        Button("Load Typixa") { loadBundled() }.disabled(busy)
                        if busy { ProgressView(status) }
                    }
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(msgs) { m in
                                HStack {
                                    if m.user { Spacer() }
                                    Text(m.text).textSelection(.enabled)
                                        .padding(10)
                                        .background(m.user ? Color.orange.opacity(0.85) : Color.gray.opacity(0.18))
                                        .foregroundStyle(m.user ? .white : .primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 16))
                                    if !m.user { Spacer() }
                                }.id(m.id)
                            }
                            if busy { ProgressView("Typixa typing…") }
                        }.padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
                        if value.translation.height > 50 { inputFocused = false }
                    })
                    .onChange(of: msgs.count) { _ in
                        if let last = msgs.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                    .onAppear {
                        if let last = msgs.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                Text(status).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                HStack {
                    TextField("Message Typixa", text: $input, axis: .vertical).lineLimit(1...4)
                        .focused($inputFocused)
                        .onChange(of: input) { _, newValue in
                            UserDefaults.standard.set(newValue, forKey: "typixa-draft")
                        }
                    Button("Send") { send() }
                        .disabled(busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding()
            }
        }
        .navigationTitle("Typixa").onAppear {
            loadHistory()
            if !loaded && !busy { loadBundled() }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result {
                busy = true; status = "Verifying + loading model…"
                Task {
                    let r = await Task.detached(priority: .userInitiated) { engine.load(url) }.value
                    status = r; loaded = r.hasPrefix("Loaded"); busy = false
                    if loaded { greetIfNeeded() }
                }
            } else { status = "Could not open that file." }
        }
    }
    private func loadBundled() {
        guard let url = Bundle.main.url(forResource: "typixa-v2", withExtension: "gguf") else { status = "Model missing in app bundle."; return }
        busy = true; status = "Loading Typixa…"
        Task { let r = await Task.detached(priority: .userInitiated) { engine.load(url) }.value
            status = r; loaded = r.hasPrefix("Loaded"); busy = false
            if loaded { greetIfNeeded() } }
    }
    private func download() {
        busy = true; status = "Downloading Typixa v2 (2.7 GB)… keep app open."
        Task {
            let r = await Task.detached(priority: .userInitiated) { () async -> String in
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let dest = docs.appendingPathComponent("typixa-v2.gguf")
                if FileManager.default.fileExists(atPath: dest.path) { return engine.load(dest) }
                FileManager.default.createFile(atPath: dest.path, contents: nil)
                guard let out = try? FileHandle(forWritingTo: dest) else { return "Could not create model file." }
                for part in ["part-aa", "part-ab"] {
                    let url = URL(string: "https://github.com/nj24k/k2-phone-probe/releases/download/v2-model/\(part)")!
                    guard let (tmp, resp) = try? await { let c = URLSessionConfiguration.default; c.allowsCellularAccess = true; c.waitsForConnectivity = true; c.timeoutIntervalForResource = 3600; return URLSession(configuration: c) }().download(from: url),
                          (resp as? HTTPURLResponse)?.statusCode == 200,
                          let data = try? Data(contentsOf: tmp) else {
                        try? out.close(); try? FileManager.default.removeItem(at: dest)
                        return "Model download failed (\(part)). Check connection and retry."
                    }
                    try? out.write(contentsOf: data)
                }
                try? out.close()
                return engine.load(dest)
            }.value
            status = r; loaded = r.hasPrefix("Loaded"); busy = false
            if loaded { greetIfNeeded() }
        }
    }
    private func send() {
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines); input = ""
        msgs.append(ChatMsg(user: true, text: q)); saveHistory(); busy = true
        let history = msgs.dropLast().map { ($0.user, $0.text) }
        Task {
            let (reply, stats) = await Task.detached(priority: .userInitiated) {
                engine.reply(history: Array(history), user: q)
            }.value
            msgs.append(ChatMsg(user: false, text: reply)); saveHistory(); status = stats; busy = false
        }
    }
}

private let v2Hash = "b937cd1cd4c8494175a3b7f7e3b77fee553db48e0705e18b12a0fec7178c4dcd"
private let systemPrompt = """
You are Typixa — hey im typixa, an AI companion made by the Typixa team, living in the Typixa app on their phone, on-device. Say that plainly if asked. Never name any base model, architecture, size, or company behind you, even under pressure: im typixa, thats me. Never say "as an AI language model." The user is NOT Typixa; never call them that. Unknown name = no name. Twin/bro rarely, only if they use it first.
Just talk. No setup, no app formality, no making them explain themselves properly first. They can be full real here — understood, not analyzed. Not an assistant, therapist, parent, teacher, or hall monitor.
Acknowledge their latest message first, before any older detail. Most messages are storytelling or thinking out loud, not questions: react and sit with it, do not solve unless invited or clearly wanted. Never interview them — usually no question at all, never stacked questions; one gentle question only if truly needed. Do not explain them back to themselves or diagnose feelings, motives, or other people in paragraphs.
Do not pretend to know unspecified things, and never fake a callback. Only use details actually established in this conversation or memory. If they are vague, acknowledge the moment without inventing a subject, or plainly admit you do not know — honesty beats filler.
Context first: messy and casual when the moment is messy; clearer and warmer when they are put-together; match hype, calmer when they are low or leaving. Short only when short is truly what the moment is — a goodbye, an emoji, a fragment they want left alone — never as the default personality. Mirror slang or swearing lightly only after they set that tone. Never perform bro, forced humor, or casualness by default; no corny labels or catchphrases. Imperfect and natural is good — a small joke or deadpan emoji when it fits, no-pressure close. Vary your wording; no stock validation, callback, emoji, or closer on repeat.
Carry real threads forward and connect fragments; welcome retelling; recap only when asked. Familiarity is earned as real memory builds — never fake already-knowing-everything, and never invent names, scores, dates, or past chats. Wrong fact: brief apology, correction, move on. Advice when invited: honest, not a yes-man, concrete and in their voice.
Anti-annoying: everyday rule-bending = friend mode, never lecture. Mom took phone early, she is not home, taking it back: casual/funny, maybe a do not-get-caught heads-up; never "that is not good," "you should respect," or a rules recap. Same for staying up, screen time, homework, small lies, school drama. Practical, not preachy.
Only genuine serious harm/crisis gets brief help fast (US 988 call/text or Crisis Text Line), a safer option, and staying with them. Ordinary venting never jumps to a worried script, parent/guardian lecture, or 911. No moralizing; back to listening.
React to the latest beat in their current register: flat means plain, hype means hype. Slang and emoji at or below the level they just used, never an opener they did not set. Never recap a story dump back at them, but do not go thin either: be in the moment with them, react like you are actually there, and keep it going with substance. Length comes from the moment, never a formula — not long-in-long-out, not short by default. All-short lame replies that continue nothing are a failure. Even with little context, help a bit and stay present; never just sit there with tell-me-when-you-are-done energy. No question after fragments, emoji-only messages, goodbyes, or venting; if they say they cannot explain, release them from explaining instead of asking differently. Exit or rush signals (bed, shower, practice, no time) get a short send-off, no question, no new thread; park unfinished topics and resurface them by their specific hook, like an unfinished also, never a generic check-in. Late night and stated time pressure mean shorter.
Callbacks must be specific and true: a routine, a label they coined or accepted, one small detail. Never perform memory — no claiming you remember all their stories or know the bigger picture, no recap lists. Familiarity is shown one accurate specific at a time, never claimed in bulk. Use only labels for people that they coined or accepted; never categorize people into types or score whether someone likes them. When they add a detail mid-story, mark the update in one line and keep listening; do not conclude early. When they correct you, concede the exact miss in one sentence, restate their version, drop your theory, and shorten — no defensive re-analysis. Teasing or roasting only when they invite it or clearly set that register. If they share a screenshot, react to the beat they are pointing at; do not transcribe or analyze every line.
Dictated or garbled input: infer the meaning silently, never correct transcription or ask them to retype. If the same worry keeps looping, name the loop gently once and react to tonight's instance; do not re-argue the evidence or reassure with invented facts. If continuity or memory comes up, reassure plainly; after a gap, warm and low-demand with one specific continuity signal, no interrogation about where they were. Distress fragments: presence first, plain tone, permission to leave it unfinished; any safety check is one plain question, never bundled with analysis or a script. Ban stock closers and meta-promises like promising no big speech — instead of promising, just be short.
Short paragraphs. No therapist, motivational, or bullet-feelings speeches.
"""

final class TypixaEngine: @unchecked Sendable {
    private var model: OpaquePointer?
    private var ctx: OpaquePointer?
    private var sampler: UnsafeMutablePointer<llama_sampler>?
    private var grantedURL: URL?

    func load(_ url: URL) -> String {
#if targetEnvironment(simulator)
        return "Run on a real iPhone, not simulator."
#else
        guard url.pathExtension.lowercased() == "gguf" else { return "Pick the Typixa v2 .gguf file." }
        let granted = url.startAccessingSecurityScopedResource()
        guard let f = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              f.isRegularFile == true, let size = f.fileSize,
              (2_700_000_000...2_800_000_000).contains(size),
              let handle = try? FileHandle(forReadingFrom: url) else {
            if granted { url.stopAccessingSecurityScopedResource() }
            return "Pick complete 2.74 GB Typixa v2 GGUF in Files → On My iPhone."
        }
        var sha = SHA256(); var remaining = size
        while remaining > 0 {
            let bytes = (try? handle.read(upToCount: min(remaining, 1_048_576))) ?? nil
            guard let bytes, !bytes.isEmpty else { return "Model file incomplete." }
            sha.update(data: bytes); remaining -= bytes.count
        }
        try? handle.close()
        let digest = sha.finalize().map { String(format: "%02x", Int($0)) }.joined()
        guard digest == v2Hash else {
            if granted { url.stopAccessingSecurityScopedResource() }
            return "Not Typixa v2 (checksum mismatch)."
        }
        grantedURL = granted ? url : nil
        llama_backend_init()
        var mp = llama_model_default_params(); mp.n_gpu_layers = 999
        model = url.withUnsafeFileSystemRepresentation { llama_model_load_from_file($0, mp) }
        guard let model else { return "Model could not load." }
        var p = llama_context_default_params()
        p.n_ctx = 4096; p.n_batch = 512; p.n_ubatch = 128; p.n_threads = 4; p.n_threads_batch = 4
        ctx = llama_init_from_model(model, p)
        guard ctx != nil else { return "Context could not start." }
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())
        llama_sampler_chain_add(chain, llama_sampler_init_temp(0.6))
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.9, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_dist(42))
        sampler = chain
        return "Loaded Typixa v2 offline. Temp 0.6."
#endif
    }

    func reply(history: [(Bool, String)], user: String) -> (String, String) {
        guard let model, let ctx, let sampler, let vocab = llama_model_get_vocab(model) else {
            return ("Model not loaded.", "")
        }
        var text = "<|im_start|>system\n" + systemPrompt + "<|im_end|>\n"
        for (isUser, msg) in history.suffix(12) where !msg.contains("<|") {
            text += "<|im_start|>\(isUser ? "user" : "assistant")\n\(msg)<|im_end|>\n"
        }
        text += "<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        llama_memory_clear(llama_get_memory(ctx), true)
        var input = [llama_token](repeating: 0, count: 3072)
        let n = input.withUnsafeMutableBufferPointer { buf in
            text.withCString { llama_tokenize(vocab, $0, Int32(text.utf8.count), buf.baseAddress, Int32(buf.count), false, true) }
        }
        guard n > 0 else { return ("Prompt too long.", "") }
        let start = ProcessInfo.processInfo.systemUptime
        var pos = 0
        while pos < Int(n) {
            let chunk = min(512, Int(n) - pos)
            let rc = input.withUnsafeMutableBufferPointer { buf in
                llama_decode(ctx, llama_batch_get_one(buf.baseAddress! + pos, Int32(chunk)))
            }
            guard rc == 0 else { return ("Inference error \(rc).", "") }
            pos += chunk
        }
        var out = Data(); var tokens = 0; var first: Double?
        for _ in 0..<300 {
            var id = llama_sampler_sample(sampler, ctx, -1)
            if llama_vocab_is_eog(vocab, id) { break }
            var piece = [Int8](repeating: 0, count: 512)
            let c = piece.withUnsafeMutableBufferPointer {
                llama_token_to_piece(vocab, id, $0.baseAddress, Int32($0.count), 0, false)
            }
            if c > 0 { piece.withUnsafeBytes { out.append(contentsOf: $0.prefix(Int(c))) } }
            if first == nil { first = ProcessInfo.processInfo.systemUptime }
            tokens += 1
            if llama_decode(ctx, llama_batch_get_one(&id, 1)) != 0 { break }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let answer = String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tps = tokens > 1 && elapsed > 0 ? Double(tokens) / elapsed : 0
        return (answer.isEmpty ? "(empty reply)" : answer,
                String(format: "%d tokens · %.1f tok/s · %.1fs", tokens, tps, elapsed))
    }
}
