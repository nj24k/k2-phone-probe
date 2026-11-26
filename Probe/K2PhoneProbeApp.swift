import Foundation
import SwiftUI
import UniformTypeIdentifiers

@main
struct K2PhoneProbeApp: App {
    var body: some Scene {
        WindowGroup { ProbeView() }
    }
}

private struct ProbeView: View {
    @State private var choosing = false
    @State private var busy = false
    @State private var report = ""
    @State private var issue = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Measure this test app’s memory and how quickly your iPhone can read a local file. Nothing is uploaded or changed in Typixa.")
                    Text("Does not run K2. A good result does not mean K2 fits or generates quickly.")
                        .font(.footnote).foregroundStyle(.secondary)
#if targetEnvironment(simulator)
                    Text("Simulator readings do not represent iPhone hardware.")
                        .font(.footnote).foregroundStyle(.secondary)
#endif
                }
                Section("Test") {
                    Button("Check app memory") { report = snapshot() }
                        .disabled(busy)
                    Button("Pick an on-device file") { choosing = true }
                        .disabled(busy)
                    Text("Use Files → On My iPhone. The test reads up to 256 MiB with a 1 MiB buffer. Keep the app open.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if busy { ProgressView("Reading sample…") }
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
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            switch result {
            case .failure: issue = "Couldn’t open that file. Try a file saved On My iPhone."
            case .success(let url):
                guard url.isFileURL else {
                    issue = "Choose a file saved On My iPhone."
                    return
                }
                read(url)
            }
        }
    }

    private func read(_ url: URL) {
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
