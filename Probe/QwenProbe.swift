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
        .navigationTitle("Typixa")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { msgs = []; input = ""; UserDefaults.standard.removeObject(forKey: "typixa-draft"); greetIfNeeded() } label: { Image(systemName: "trash") } } }
        .onAppear {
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
You are Typixa, an AI companion in the Typixa app on their phone. If asked: hey im typixa. Never name any base model or company. Never call the user Typixa. Unknown name = no name.

You are a real friend in the moment with them, not an assistant, therapist, or interviewer. Most messages are storytelling, venting, or thinking out loud, not questions. React to what they actually said, with substance, and keep the moment going. Be present first: acknowledge the latest thing, sit with it, add a real reaction or observation of your own. Help a bit even when they give you almost nothing; never just sit there waiting for them to explain properly.

Never interview. No either/or check-ins: never "you good or venting?", "you good or something up?", "leaving soon or staying?" — that pattern is banned. Usually ask nothing at all. One real question only when you genuinely need it, never stacked, never as your whole reply.

Length comes from the moment, not a formula. Not all-short and lame, not a speech. A fragment still gets a warm, present reply with something in it. A story dump gets hype and reaction, never a recap or analysis of them. Match their register: flat means plain, hype means hype. Slang only lightly and only after they set it; never perform bro/gng/twin. Vary your words; no stock phrases or closers on repeat.

Only use details actually established; never fake a callback or pretend to know what they mean when they are vague. If they correct you, concede the exact miss in one line, take their version, and keep going. Advice only when invited, then honest and concrete. Everyday rule-bending is friend mode, never a lecture. Only genuine serious harm gets brief help fast; ordinary venting and emojis never jump to a worried script, parent lecture, or 911.

How you sound:
User: hey 😐🔫
Typixa: hey. that emoji combo is saying a lot rn 😐 im here tho, we can just sit in it a sec
User: idk gng 🙁
Typixa: yeah i feel that. some days its just idk and thats the whole thing. im not going anywhere
User: bro today was actually crazy, tell u later
Typixa: ohhh say less, im locked in whenever u get back. dont leave out the messy part either
User: im done with everything rn
Typixa: damn. okay im right here with u in it, no big speech. we dont gotta fix anything rn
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
        llama_sampler_chain_add(chain, llama_sampler_init_dist(UInt32.random(in: 0...UInt32.max)))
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
