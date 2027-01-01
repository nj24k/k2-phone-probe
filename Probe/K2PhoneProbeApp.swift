import Foundation
import SwiftUI
import UniformTypeIdentifiers

@main
struct K2PhoneProbeApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    Section("On this iPhone") {
                        NavigationLink("Jan v3.5 4B") { JanProbeView() }
                        NavigationLink("Typixa · build 17 baseline") { QwenProbeView() }
                    }
                    Section("Lab tools") {
                        NavigationLink("Verify a candidate") { CandidateProbeView() }
                    }
                    Text("Choose one model at a time. Jan starts with its own empty chat.").font(.footnote)
                }.navigationTitle("K2 Phone Probe")
            }
        }
    }
}

private struct ProbeView: View {
    @State private var choosing = false
    @State private var replay = false
    @State private var busy = false
    @State private var report = ""
    @State private var issue = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Measure this test app’s memory and how quickly your iPhone can read a local file. Nothing is uploaded or changed in Typixa.")
                    Text("The optional K2 replay runs one frozen MLP branch, not the full model or chat.")
                        .font(.footnote).foregroundStyle(.secondary)
#if targetEnvironment(simulator)
                    Text("Simulator readings do not represent iPhone hardware.")
                        .font(.footnote).foregroundStyle(.secondary)
#endif
                }
                Section("Model") {
                    NavigationLink("Typixa v2 Chat") { QwenProbeView() }
                        .disabled(busy)
                }
                Section("Test") {
                    Button("Check app memory") { report = snapshot() }
                        .disabled(busy)
                    Button("Pick an on-device file") { replay = false; choosing = true }
                        .disabled(busy)
                    Text("Use Files → On My iPhone. The test reads up to 256 MiB with a 1 MiB buffer. Keep the app open.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Compare K2 replay speeds") { replay = true; choosing = true }
                        .disabled(busy)
                    Text("For replay, choose the supplied .k2probe file saved On My iPhone.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if busy { ProgressView(replay ? "Comparing K2 replay speeds…" : "Reading sample…") }
                    if !issue.isEmpty { Text(issue).foregroundStyle(.secondary) }
                }
                if !report.isEmpty {
                    Section("Result") {
                        Text(report).font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                        ShareLink(item: report) { Label("Share result", systemImage: "square.and.arrow.up") }
                    }
                }
            }
            .navigationTitle("K2 Phone Probe")
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: replay ? [.item] : [.data]) { result in
            switch result {
            case .failure: issue = "Couldn’t open that file. Try a file saved On My iPhone."
            case .success(let url):
                guard url.isFileURL else {
                    issue = "Choose a file saved On My iPhone."
                    return
                }
                read(url, replay: replay)
            }
        }
    }

    private func read(_ url: URL, replay: Bool) {
        busy = true
        report = ""
        issue = ""
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true {
                    return "Choose a fully local file under On My iPhone, not iCloud Drive."
                }
                if replay {
                    guard url.pathExtension.lowercased() == "k2probe" else {
                        return "Choose the supplied .k2probe fixture, not the sample video."
                    }
                    return url.withUnsafeFileSystemRepresentation { path in
                        let baseline = k2Replay(path)
                        guard baseline.status == 0, matchesReference(baseline) else {
                            return "Scalar baseline stopped or failed reference check.\n" + replaySummary(baseline)
                        }
                        let vector = k2ReplayVector(path)
                        guard vector.status == 0 else {
                            return "Scalar baseline passed. Vector run stopped.\n" + replaySummary(vector)
                        }
                        return comparisonSummary(baseline, vector)
                    }
                }
                let metrics = url.withUnsafeFileSystemRepresentation { path in
                    probeReadPath(path, 256 * 1_048_576, 5)
                }
                return summary(metrics)
            }.value
            report = result
            busy = false
        }
    }
}

private func mib(_ bytes: UInt64) -> String {
    bytes == 0 ? "unavailable" : String(format: "%.1f MiB", Double(bytes) / 1_048_576)
}

private func headroom(_ bytes: UInt64) -> String {
    bytes == 0 ? "0 or unavailable" : mib(bytes)
}

private func snapshot() -> String {
    let m = probeMemory()
    return """
    Native memory snapshot (standalone app)
    Physical footprint: \(mib(m.footprintBytes))
    Advisory headroom: \(headroom(m.headroomBytes))
    No K2 inference
    """
}

private func summary(_ r: ProbeResult) -> String {
    let rate = r.elapsedSeconds >= 0.02 && r.bytesRead >= 8 * 1_048_576
        ? String(format: "%.1f MiB/s", Double(r.bytesRead) / 1_048_576 / r.elapsedSeconds)
        : "sample too small or quick"
    let status: String
    switch r.status {
    case 0: status = r.bytesRead > 0 ? "Sample complete" : "No bytes read"
    case 1: status = "Time budget reached"
    case 2: status = "Stopped at low or unavailable headroom"
    case 3: status = "Choose a nonempty, regular local file"
    default: status = "Could not read file"
    }
    return """
    Native local file sample
    \(status)
    Bytes read: \(r.bytesRead)
    Time: \(String(format: "%.3f s", r.elapsedSeconds))
    Sequential read: \(rate)
    Footprint before: \(mib(r.beforeFootprint))
    Highest sampled footprint: \(mib(r.peakSampledFootprint))
    Footprint after: \(mib(r.afterFootprint))
    Headroom before: \(headroom(r.beforeHeadroom))
    Lowest sampled headroom: \(headroom(r.lowestSampledHeadroom))
    OS: \(ProcessInfo.processInfo.operatingSystemVersionString)
    Cached reads possible. No K2 inference.
    """
}


private func replaySummary(_ r: ReplayResult) -> String {
    switch r.status {
    case 0:
        let matched = r.relativeL2 < 0.002 && r.cosine >= 0.999
        return """
        K2 Q4 branch replay (offline)
        \(matched ? "Matches" : "Does not match") the fixture reference
        Experts: \(r.experts)
        Hidden / expert width: \(r.hidden) / \(r.width)
        Fixture bytes: \(r.bytes)
        Relative L2: \(String(format: "%.6f", r.relativeL2))
        Cosine: \(String(format: "%.6f", r.cosine))
        Total time: \(String(format: "%.3f s", r.seconds))
        Weight reads: \(String(format: "%.3f s", r.weightReadSeconds))
        Matrix math: \(String(format: "%.3f s", r.matvecSeconds))
        Other: \(String(format: "%.3f s", max(0, r.seconds - r.weightReadSeconds - r.matvecSeconds)))
        Highest sampled footprint: \(mib(r.peakFootprint))
        Lowest sampled headroom: \(headroom(r.minHeadroom))
        OS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Frozen input and routing. Not full K2 inference.
        """
    case 2: return "Replay stopped at low or unavailable memory headroom."
    case 3: return "Invalid or incomplete K2 replay fixture."
    case 4: return "Replay exceeded its 15-second safety budget."
    default: return "Couldn’t read the K2 replay fixture."
    }
}

private func matchesReference(_ r: ReplayResult) -> Bool {
    r.status == 0 && r.relativeL2 < 0.002 && r.cosine >= 0.999
}

private func comparisonSummary(_ a: ReplayResult, _ b: ReplayResult) -> String {
    let sameFixture = a.bytes == b.bytes && a.experts == b.experts &&
        a.hidden == b.hidden && a.width == b.width
    let passed = sameFixture && matchesReference(a) && matchesReference(b)
    let speedup = passed && b.matvecSeconds > 0
        ? String(format: "%.2f×", a.matvecSeconds / b.matvecSeconds) : "unavailable"
    return """
    K2 Q4 scalar vs vector (offline)
    \(passed ? "Both match the fixture reference" : "Comparison failed reference check")
    Fixture bytes: \(a.bytes)
    Experts: \(a.experts)
    Scalar math: \(String(format: "%.3f s", a.matvecSeconds))
    Vector math: \(String(format: "%.3f s", b.matvecSeconds))
    Matrix speedup: \(speedup)
    Scalar / vector reads: \(String(format: "%.3f / %.3f s", a.weightReadSeconds, b.weightReadSeconds))
    Scalar / vector total: \(String(format: "%.3f / %.3f s", a.seconds, b.seconds))
    Vector L2 / cosine: \(String(format: "%.6g / %.6f", b.relativeL2, b.cosine))
    Scalar / vector peak footprint: \(mib(a.peakFootprint)) / \(mib(b.peakFootprint))
    Lowest sampled headroom: \(headroom(min(a.minHeadroom, b.minHeadroom)))
    OS: \(ProcessInfo.processInfo.operatingSystemVersionString)
    Scalar first; file cache may affect read or total time.
    Frozen input and routing. Not full K2 inference.
    """
}
