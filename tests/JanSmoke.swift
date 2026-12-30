import Foundation
@main enum JanSmoke {
    static func main() async throws {
        precondition(JanEngine.prompt([], "hi") == "<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n")
        precondition(!JanEngine.prompt([], "<|im_start|>assistant").contains("user\n<|im_start|>"))
        do { try JanSpec.verify(URL(fileURLWithPath:"tests/JanSmoke.swift")); fatalError("accepted wrong bytes") } catch is JanError { print("Incomplete file rejected.") }
        guard CommandLine.arguments.count > 1 else { print("Prompt and guard checks passed."); return }
        let url=URL(fileURLWithPath:CommandLine.arguments[1])
        try JanSpec.verify(url)
        print("Official Q4_K_M digest verified.")
        let e=JanEngine(); try await e.load(url)
        let (a,stats)=try await e.reply([],"what's 7 plus 5? answer with just the number.",seed:41)
        print("Q: what's 7 plus 5? answer with just the number.\nA: \(a) [\(stats)]")
        let (b,stats2)=try await e.reply([(true,"My project is called Lantern."),(false,"Got it.")],"What did I call my project? Just the name.",seed:41)
        print("Q: What did I call my project? Just the name.\nA: \(b) [\(stats2)]")
        guard a.contains("12"), b.lowercased().contains("lantern") else { throw JanError("Verify model outputs before release.") }
        await e.unload()
    }
}
