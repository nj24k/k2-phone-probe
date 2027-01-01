import CryptoKit
import Foundation

struct CandidateManifest: Decodable, Sendable {
    let schemaVersion: Int
    let modelID: String
    let sourceRevision: String
    let filename: String
    let bytes: UInt64
    let sha256: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case modelID = "model_id"
        case sourceRevision = "source_revision"
        case filename, bytes, sha256
    }

    static func load(_ url: URL) throws -> Self {
        try withLocalFile(url) { handle, size in
            guard url.pathExtension.lowercased() == "json", size > 0, size <= 16_384 else {
                throw CandidateError("Choose a JSON candidate manifest under 16 KiB.")
            }
            guard let data = try handle.read(upToCount: Int(size) + 1), data.count == Int(size) else {
                throw CandidateError("Couldn’t read the complete manifest.")
            }
            let manifest: Self
            do { manifest = try JSONDecoder().decode(Self.self, from: data) }
            catch { throw CandidateError("The manifest is missing required fields or contains invalid JSON.") }
            guard manifest.schemaVersion == 1 else {
                throw CandidateError("This probe supports candidate manifest version 1.")
            }
            let digest = manifest.sha256
            guard !manifest.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !manifest.sourceRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  manifest.modelID.count <= 120, manifest.sourceRevision.count <= 160,
                  manifest.filename.count <= 255,
                  manifest.filename == URL(fileURLWithPath: manifest.filename).lastPathComponent,
                  manifest.filename.hasSuffix(".gguf"), manifest.bytes >= 8,
                  digest.count == 64 && digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw CandidateError("Check the model identity, filename, byte count and lowercase SHA-256 in the manifest.") }
            return manifest
        }
    }

    func verify(_ url: URL, copyingTo output: FileHandle? = nil,
                progress: @Sendable (UInt64) throws -> Void) throws {
        guard url.lastPathComponent == filename else {
            throw CandidateError("Choose \(filename) from Files.")
        }
        try Self.withLocalFile(url) { handle, size in
            guard size == bytes else {
                throw CandidateError("File size differs from the manifest. Choose the exact GGUF.")
            }
            guard let header = try handle.read(upToCount: 4), header == Data("GGUF".utf8) else {
                throw CandidateError("The file doesn’t start with a GGUF header.")
            }
            var hash = SHA256()
            hash.update(data: header)
            try output?.write(contentsOf: header)
            var offset: UInt64 = 4
            try progress(offset)
            while offset < bytes {
                try Task.checkCancellation()
                let read = try autoreleasepool {
                    let count = Int(min(1_048_576, bytes - offset))
                    guard let block = try handle.read(upToCount: count), !block.isEmpty else {
                        throw CandidateError("The GGUF ended before its expected length.")
                    }
                    hash.update(data: block)
                    try output?.write(contentsOf: block)
                    return UInt64(block.count)
                }
                offset += read
                try progress(offset)
            }
            guard (try handle.read(upToCount: 1))?.isEmpty != false else {
                throw CandidateError("The GGUF changed size during verification.")
            }
            let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == sha256 else {
                throw CandidateError("The GGUF’s SHA-256 differs from the manifest.")
            }
        }
    }

    private static func withLocalFile<T>(_ url: URL, read: (FileHandle, UInt64) throws -> T) throws -> T {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, values.isRegularFile == true, values.isUbiquitousItem != true,
              values.isSymbolicLink != true, let size = values.fileSize, size >= 0
        else { throw CandidateError("Choose a local file under On My iPhone.") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try read(handle, UInt64(size))
    }
}

struct CandidateError: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

private struct DeviceSample: Sendable {
    let footprint: UInt64
    let headroom: UInt64
    let thermal: String

    init() {
        let memory = probeMemory()
        footprint = memory.footprintBytes
        headroom = memory.headroomBytes
        thermal = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }

    static func format(_ bytes: UInt64) -> String {
        bytes == 0 ? "Unavailable" : String(format: "%.1f MiB", Double(bytes) / 1_048_576)
    }
}

private struct CandidateReceipt: Sendable {
    let seconds: TimeInterval
    let start: DeviceSample
    let end: DeviceSample
    let selectedFile: URL
}

struct CandidateProbeView: View {
    private enum Pick: Equatable {
        case manifest, gguf

        var types: [UTType] {
            switch self {
            case .manifest: [.json]
            case .gguf: [UTType(filenameExtension: "gguf") ?? .data, .data]
            }
        }
    }

    @State private var picking = false
    @State private var selected: Pick = .manifest
    @State private var manifest: CandidateManifest?
    @State private var receipt: CandidateReceipt?
    @State private var sample = DeviceSample()
    @State private var worker: Task<CandidateReceipt, Error>?
    @State private var received: UInt64 = 0
    @State private var issue: String?

    var body: some View {
        Form {
            Section {
                Text("Verify a lab candidate’s exact byte count and SHA-256. Choose both files from On My iPhone.")
            }
            Section("Candidate") {
                Button {
                    selected = .manifest
                    picking = true
                } label: {
                    Label(manifest == nil ? "Choose manifest" : "Change manifest", systemImage: "doc.text")
                }
                .disabled(worker != nil)

                if let manifest {
                    LabeledContent("Model", value: manifest.modelID)
                    LabeledContent("Revision", value: manifest.sourceRevision)
                    LabeledContent("Expected size", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: manifest.bytes), countStyle: .file))
                    Button {
                        selected = .gguf
                        picking = true
                    } label: {
                        Label("Choose GGUF", systemImage: "doc.badge.checkmark")
                    }
                    .disabled(worker != nil)
                }
                if let manifest, worker != nil {
                    ProgressView("Verifying GGUF…", value: Double(received), total: Double(manifest.bytes))
                    Button("Cancel verification") { worker?.cancel() }
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .accessibilityAddTraits(.isStaticText)
                }
            }

            if let receipt, let manifest {
                Section {
                    Label("Matches manifest", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(manifest.sha256).font(.caption.monospaced()).textSelection(.enabled)
                        .accessibilityLabel("Verified SHA-256: \(manifest.sha256)")
                    LabeledContent("Verification time", value: String(format: "%.1f s", receipt.seconds))
                    LabeledContent("Process footprint", value: "\(DeviceSample.format(receipt.start.footprint)) → \(DeviceSample.format(receipt.end.footprint))")
                    LabeledContent("Thermal state", value: "\(receipt.start.thermal) → \(receipt.end.thermal)")
                    if let profile = CandidateGPTProfile.select(manifest) {
                        NavigationLink {
                            ImportedChatView(manifest: manifest, profile: profile, file: receipt.selectedFile)
                        } label: {
                            Label("Open offline chat", systemImage: "bubble.left.and.bubble.right")
                        }
                    } else {
                        Text("Generation is available for the pinned Qwen 2B and Typixa Mini Q4 files.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Verification result")
                } footer: {
                    Text("Matches the supplied manifest. Use a manifest from a trusted lab source.")
                }
            }

            Section {
                LabeledContent("Process footprint", value: DeviceSample.format(sample.footprint))
                LabeledContent("Advisory headroom", value: sample.headroom == 0 ? "Zero or unavailable" : DeviceSample.format(sample.headroom))
                LabeledContent("Thermal state", value: sample.thermal)
                Button("Refresh reading") { sample = DeviceSample() }
#if targetEnvironment(simulator)
                Text("Simulator readings describe this simulator process.").font(.footnote)
#endif
            } header: {
                Text("Current device reading")
            } footer: {
                Text("The check reads the file in bounded chunks. Opening chat stages a verified private copy.")
            }
        }
        .navigationTitle("Candidate check")
        .fileImporter(isPresented: $picking, allowedContentTypes: selected.types) { outcome in
            do {
                let url = try outcome.get()
                switch selected {
                case .manifest:
                    manifest = try CandidateManifest.load(url)
                    receipt = nil
                    issue = nil
                case .gguf:
                    if let manifest { verify(manifest, file: url) }
                }
            } catch {
                issue = error is CandidateError ? error.localizedDescription : "Couldn’t read that file. Try one saved On My iPhone."
            }
        }
        .onDisappear { worker?.cancel() }
    }

    private func verify(_ manifest: CandidateManifest, file: URL) {
        guard worker == nil else { return }
        receipt = nil
        received = 0
        issue = nil
        let task = Task.detached(priority: .userInitiated) {
            let start = DeviceSample()
            let started = ProcessInfo.processInfo.systemUptime
            try manifest.verify(file) { offset in
                let chunk = 64 * UInt64(1_048_576)
                if offset > 4, (offset - 4) % chunk < 1_048_576 || offset == manifest.bytes {
                    Task { @MainActor in
                        if worker != nil { received = max(received, offset) }
                    }
                }
            }
            try Task.checkCancellation()
            return CandidateReceipt(seconds: ProcessInfo.processInfo.systemUptime - started,
                                    start: start, end: DeviceSample(), selectedFile: file)
        }
        worker = task
        Task { @MainActor in
            defer {
                worker = nil
                sample = DeviceSample()
            }
            do { receipt = try await task.value }
            catch is CancellationError { issue = "Verification canceled." }
            catch { issue = error is CandidateError ? error.localizedDescription : "Couldn’t finish reading the GGUF." }
        }
    }
}
#endif
