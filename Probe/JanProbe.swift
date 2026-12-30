import Foundation
import CryptoKit
import llama
#if os(iOS)
import SwiftUI
#endif

enum JanSpec {
    static let name = "Jan v3.5 4B"
    static let bytes = 2_716_066_656
    static let sha = "2f5305d93100ad9105eeb47c45ef1af99ba6d568c734fc267b0628b3be41c07a"
    static let url = URL(string: "https://huggingface.co/janhq/Jan-v3.5-4B-gguf/resolve/2b0fcab0066198e78f7c004a0815179fbce13985/Jan-v3.5-4B-Q4_K_M.gguf")!
    static func verify(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true && values.fileSize == bytes else { throw JanError("Incomplete Jan model. Download it again.") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha256 = SHA256()
        while true {
            let consumed: Int = try autoreleasepool {
                guard let block = try handle.read(upToCount: 1_048_576), !block.isEmpty else { return 0 }
                sha256.update(data: block); return block.count
            }
            if consumed == 0 { break }
        }
        guard sha256.finalize().map({ String(format:"%02x", $0) }).joined() == sha else { throw JanError("Jan verification failed. Download it again.") }
    }
}
struct JanError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// One context per selected screen. Never uses chat history from the baseline.
// Native messages-only Jan chat template: no tools, synthetic system persona or think prefix.
actor JanEngine {
    private var model: OpaquePointer?
    private var ctx: OpaquePointer?
    func unload() {
        if let ctx { llama_free(ctx); self.ctx = nil }
        if let model { llama_model_free(model); self.model = nil }
    }
    deinit { if let ctx { llama_free(ctx) }; if let model { llama_model_free(model) } }
    func load(_ url: URL) throws {
        unload()
#if os(iOS)
        let headroom = probeMemory().headroomBytes
        if headroom > 0 && headroom < UInt64(JanSpec.bytes + 440 * 1024 * 1024) {
            throw JanError("Not enough available memory now. Close other apps, then retry.")
        }
#endif
        llama_backend_init()
        var mp = llama_model_default_params(); mp.n_gpu_layers = 999; mp.load_mode = LLAMA_LOAD_MODE_MMAP
        guard let m = url.withUnsafeFileSystemRepresentation({ llama_model_load_from_file($0, mp) }) else { throw JanError("Jan could not load on this device.") }
        model = m
        var p = llama_context_default_params()
        p.n_ctx = 1024; p.n_batch = 64; p.n_ubatch = 32
        p.n_threads = 4; p.n_threads_batch = 4
        guard let c = llama_init_from_model(m, p) else { unload(); throw JanError("Not enough memory for Jan’s context.") }
        ctx = c
    }
    static func prompt(_ history: [(Bool,String)], _ user: String) -> String {
        func literal(_ str: String) -> String { str.replacingOccurrences(of:"<|", with:"< |") }
        return history.map { "<|im_start|>" + ($0.0 ? "user":"assistant") + "\n" + literal($0.1) + "<|im_end|>\n" }.joined()
            + "<|im_start|>user\n" + literal(user) + "<|im_end|>\n<|im_start|>assistant\n"
    }
    func reply(_ prior: [(Bool,String)], _ user: String, seed: UInt32 = .random(in: 0...UInt32.max)) throws -> (String,String) {
        guard let m = model, let c = ctx, let vocab = llama_model_get_vocab(m) else { throw JanError("Load Jan first.") }
        var turns = Array(prior.suffix(12))
        var ids = [llama_token](repeating: 0, count: 800)
        var n: Int32 = -1
        repeat {
            while turns.first?.0 == false { turns.removeFirst() }
            let prompt = JanEngine.prompt(turns, user)
            n = ids.withUnsafeMutableBufferPointer { b in prompt.withCString { llama_tokenize(vocab,$0,Int32(prompt.utf8.count),b.baseAddress,Int32(b.count),false,true) } }
            if n > 0 { break }
            if turns.isEmpty { throw JanError("Message too long for the phone test. Try a shorter one.") }
            turns.removeFirst()
        } while true
        llama_memory_clear(llama_get_memory(c), true)
        guard let s = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { throw JanError("Sampler unavailable.") }
        defer { llama_sampler_free(s) }
        llama_sampler_chain_add(s, llama_sampler_init_top_k(20))
        llama_sampler_chain_add(s, llama_sampler_init_top_p(0.8,1))
        llama_sampler_chain_add(s, llama_sampler_init_temp(0.7))
        llama_sampler_chain_add(s, llama_sampler_init_dist(seed))
        let start = ProcessInfo.processInfo.systemUptime
        var i = 0
        while i < Int(n) {
            let k = min(64,Int(n)-i)
            guard ids.withUnsafeMutableBufferPointer({ llama_decode(c,llama_batch_get_one($0.baseAddress!+i,Int32(k))) }) == 0 else { throw JanError("Couldn’t read this prompt.") }
            i += k
        }
        var out=Data(), count=0, ended=false
        for _ in 0..<224 {
            var id = llama_sampler_sample(s,c,-1)
            if llama_vocab_is_eog(vocab,id) { ended=true; break }
            var bytes=[Int8](repeating:0,count:512)
            var k=bytes.withUnsafeMutableBufferPointer { llama_token_to_piece(vocab,id,$0.baseAddress,Int32($0.count),0,false) }
            if k < 0 {
                bytes=[Int8](repeating:0,count:Int(-k))
                k=bytes.withUnsafeMutableBufferPointer { llama_token_to_piece(vocab,id,$0.baseAddress,Int32($0.count),0,false) }
            }
            guard k >= 0 else { throw JanError("Invalid token output.") }
            if k>0 { bytes.withUnsafeBytes { out.append(contentsOf:$0.prefix(Int(k))) } }
            count += 1
            guard llama_decode(c,llama_batch_get_one(&id,1)) == 0 else { throw JanError("Generation stopped early; try a fresh chat.") }
        }
        let t = ProcessInfo.processInfo.systemUptime - start
        let answer=String(decoding:out,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !answer.isEmpty else { throw JanError("Jan returned no text. Try again.") }
        return(answer,String(format:"%d tokens · %.1fs%@",count,t,ended ? "" : " · response limit"))
    }
}

#if os(iOS)
private final class JanDownloadCounter: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let progress: @Sendable (Int) -> Void
    init(_ progress:@escaping @Sendable(Int)->Void) { self.progress=progress }
    private var last = -1
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let pct = min(100, Int(totalBytesWritten * 100 / Int64(JanSpec.bytes)))
        if pct != last { last=pct; progress(pct) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

struct JanProbeView: View {
    @State private var engine = JanEngine()
    @State private var status = "One 2.72 GB Wi-Fi download. Chats run on your iPhone; nothing you type is sent online."
    @State private var ready = false
    @State private var busy = false
    @State private var draft = ""
    @State private var messages: [ChatMsg] = []
    @Environment(\.dismiss) private var dismiss
    private static func destination() throws -> URL {
        let fm=FileManager.default
        var dir=try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("JanProbe",isDirectory:true)
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        var flags=URLResourceValues(); flags.isExcludedFromBackup=true; try dir.setResourceValues(flags)
        return dir.appendingPathComponent("Jan-v3.5-4B-Q4_K_M.gguf")
    }
    var body: some View {
        VStack(alignment:.leading) {
            if !ready {
                Text("Jan v3.5 4B").font(.title2.bold()); Text("Q4_K_M · on-device · 1,024-token context").font(.caption)
                Button("Download / open Jan") { open() }.buttonStyle(.borderedProminent).disabled(busy)
            } else {
                ScrollViewReader { proxy in
                    ScrollView { LazyVStack(alignment:.leading,spacing:12) {
                        ForEach(messages) { m in
                            VStack(alignment:.leading) { Text(m.user ? "You" : "Jan").font(.caption.bold()); Text(m.text).textSelection(.enabled) }.id(m.id)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading) }
                    .onChange(of:messages.count) { _,_ in if let id=messages.last?.id { proxy.scrollTo(id,anchor:.bottom) } }
                }
                HStack { TextField("Message Jan",text:$draft,axis:.vertical).lineLimit(1...4)
                    Button("Send") { send() }.disabled(busy || draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty) }
            }
            if busy { ProgressView() }
            Text(status).font(.footnote).foregroundStyle(.secondary); Spacer(minLength:0)
        }.padding().navigationTitle("Jan phone test").navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement:.topBarLeading) { Button("Models") { dismiss() }.disabled(busy) }
            if ready { ToolbarItem(placement:.topBarTrailing) { Button("New chat") { messages=[]; draft=""; status="New local chat." }.disabled(busy) } }
        }
        .onDisappear { let e = engine; Task { await e.unload() } }
    }
    private func open() {
        guard !busy else{return}; busy=true
        Task {
            defer { busy=false }
            do {
                let file=try Self.destination()
                if !FileManager.default.fileExists(atPath:file.path) {
                    let capacity=try file.deletingLastPathComponent().resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
                    if let capacity,capacity<JanSpec.bytes+200_000_000 { throw JanError("Free at least 3 GB, then retry.") }
                    status="Downloading Jan over Wi-Fi. Keep this screen open."
                    let config=URLSessionConfiguration.ephemeral; config.allowsCellularAccess=false; config.timeoutIntervalForResource=3600
                    let session=URLSession(configuration:config); defer {session.finishTasksAndInvalidate()}
                    let tracker=JanDownloadCounter { pct in Task { @MainActor in if busy && !ready { status="Downloading Jan: \(pct)% · keep this screen open." } } }
                    let (tmp,response)=try await session.download(from:JanSpec.url,delegate:tracker)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw JanError("Download failed. Check Wi-Fi and retry.") }
                    status="Verifying download…"
                    try await Task.detached { try JanSpec.verify(tmp) }.value
                    try FileManager.default.moveItem(at:tmp,to:file)
                } else {
                    status="Verifying saved Jan…"
                    do { try await Task.detached { try JanSpec.verify(file) }.value }
                    catch { try? FileManager.default.removeItem(at:file); throw error }
                }
                status="Loading Jan…"
                try await engine.load(file); ready=true; status="Jan is ready. Chat is offline and separate from Typixa."
            } catch { status=error.localizedDescription }
        }
    }
    private func send() {
        let q=draft.trimmingCharacters(in:.whitespacesAndNewlines); guard !busy && ready && !q.isEmpty else{return}
        let prior=messages.map { ($0.user,$0.text) }; draft=""; busy=true; messages.append(.init(user:true,text:q)); status="Jan is replying…"
        Task {
            defer { busy=false }
            do { let (reply,stats)=try await engine.reply(prior,q); messages.append(.init(user:false,text:reply)); status=stats }
            catch { messages.removeLast(); draft=q; status=error.localizedDescription }
        }
    }
}
#endif
