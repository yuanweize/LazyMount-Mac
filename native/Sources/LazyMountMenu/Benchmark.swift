import Charts
import CryptoKit
import Darwin
import LazyMountCore
import SwiftUI

struct QueueBars: View {
    let snapshot: TransferSnapshot
    var body: some View {
        let scale = Double(max(1, snapshot.uploads, snapshot.queued))
        LabeledContent("Queued uploads", value: snapshot.queued.formatted())
        Meter(fraction: Double(snapshot.queued) / scale, tint: LM.sky)
        LabeledContent("Active uploads", value: snapshot.uploads.formatted())
        Meter(fraction: Double(snapshot.uploads) / scale, tint: LM.sea)
    }
}

@MainActor
final class ReadBenchmark: ObservableObject {
    @Published private(set) var samples: [Double] = []
    @Published private(set) var running = false
    @Published private(set) var bytes = 0
    @Published private(set) var total = 0
    @Published private(set) var digest: String?
    @Published private(set) var failed = false
    @Published private(set) var name = ""
    private var source: URL?
    private var readSeconds = 0.0
    var average: Double { readSeconds > 0 ? Double(bytes) / 1e6 / readSeconds : 0 }
    func repeatRead() { if let source { start(source) } }
    private var task: Task<Void, Never>?

    func choose() {
        guard !running, let window = NSApp.windows.first(where: {
            $0.isVisible && $0.identifier?.rawValue == "org.lazymount.storage-manager"
        }), window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url { self?.start(url) }
        }
    }

    func cancel() { task?.cancel() }

    func start(_ url: URL) {
        guard !running else { return }
        source = url
        readSeconds = 0
        running = true
        name = url.lastPathComponent
        samples = []
        bytes = 0
        total = 0
        digest = nil
        failed = false
        task = Task.detached(priority: .utility) { [weak self] in
            do {
                let result = try await Self.readFile(url) { [weak self] bytes, total, rate in
                    guard let self else { return }
                    self.readSeconds += Double(bytes - self.bytes) / 1e6 / rate
                    self.bytes = bytes
                    self.total = total
                    self.samples.append(rate)
                }
                await self?.finish(result, failed: false)
            } catch {
                await self?.finish(nil, failed: !Task.isCancelled)
            }
        }
    }

    private func finish(_ checksum: String?, failed: Bool) {
        self.failed = failed
        digest = checksum
        running = false
        task = nil
    }

    // Only the chosen regular file, bounded memory and at most 32 updates per run.
    nonisolated static func readFile(_ url: URL,
        progress: @MainActor @Sendable (Int, Int, Double) -> Void) async throws -> String {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        let limit = min(Int(info.st_size), 64 * 1024 * 1024)
        var hash = SHA256()
        var bytes = 0
        var buffer = Data(count: 2 * 1024 * 1024)
        while bytes < limit {
            try Task.checkCancellation()
            let size = min(buffer.count, limit - bytes)
            let start = DispatchTime.now().uptimeNanoseconds
            try buffer.withUnsafeMutableBytes { raw in
                var offset = 0
                while offset < size {
                    try Task.checkCancellation()
                    let n = Darwin.read(fd, raw.baseAddress!.advanced(by: offset), size - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw CocoaError(.fileReadUnknown) }
                    offset += n
                }
            }
            let ns = max(1, DispatchTime.now().uptimeNanoseconds - start)
            hash.update(data: buffer.prefix(size))
            bytes += size
            await progress(bytes, limit, Double(size) * 1000 / Double(ns))
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw CocoaError(.fileReadUnknown) }
        try Task.checkCancellation()
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct BenchmarkView: View {
    @ObservedObject var run: ReadBenchmark
    @State private var hoveringFile = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LM.gap) {
                GroupCard(title: "Sequential read", symbol: "speedometer") {
                    Text("Reads up to the first 64 MiB of a file. Results include system caches. SHA-256 covers only the bytes read.")
                        .foregroundStyle(.secondary)
                    if run.samples.isEmpty && !run.running {
                        Button(action: run.choose) {
                            VStack(spacing: 10) {
                                Image(systemName: "doc.badge.plus")
                                    .font(.system(size: 34, weight: .light)).foregroundStyle(.tint)
                                Text("Choose File…").font(LM.heading)
                                Text("Or drop a file here").foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 160)
                            .background(LM.iris.opacity(hoveringFile ? 0.18 : 0.06),
                                        in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16)
                                .strokeBorder(LM.iris.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [6, 5])))
                        }
                        .buttonStyle(Lift()).accessibilityLabel("Choose File…")
                        .dropDestination(for: URL.self) { urls, _ in
                            guard urls.count == 1, let file = urls.first, file.isFileURL, !run.running else { return false }
                            run.start(file)
                            return true
                        } isTargeted: { hoveringFile = $0 }
                    } else {
                        HStack {
                            if run.running {
                                Button("Cancel", action: run.cancel)
                                ProgressView(value: run.total == 0 ? nil : Double(run.bytes) / Double(run.total))
                            } else {
                                Button("Choose File…", action: run.choose).buttonStyle(.borderedProminent)
                            }
                            Text(run.name).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if run.failed {
                        Label("Could not verify the file. Choose a readable, unchanged file.", systemImage: "exclamationmark.triangle")
                    }
                }
                if !run.samples.isEmpty {
                    GroupCard(title: "Read throughput", symbol: "waveform.path.ecg") {
                        HStack {
                            Text(LM.size(UInt64(run.bytes)))
                            Spacer()
                            Text("Average read").foregroundStyle(.secondary)
                            Text(verbatim: run.average.formatted(.number.precision(.fractionLength(1))) + " MB/s")
                                .font(LM.title).monospacedDigit()
                        }
                        Chart(Array(run.samples.enumerated()), id: \.offset) { i, sample in
                            AreaMark(x: .value("Block", i + 1), y: .value("MB/s", sample))
                                .foregroundStyle(LinearGradient(colors: [LM.sea.opacity(0.32), .clear],
                                                               startPoint: .top, endPoint: .bottom))
                            LineMark(x: .value("Block", i + 1), y: .value("MB/s", sample))
                                .foregroundStyle(LM.sea).lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                            if i == run.samples.count - 1 {
                                PointMark(x: .value("Block", i + 1), y: .value("MB/s", sample))
                                    .foregroundStyle(LM.sea)
                            }
                        }.frame(height: 155)
                        if let digest = run.digest {
                            HStack {
                                Text("SHA-256").font(.headline)
                                Spacer()
                                Button("Copy checksum") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(digest, forType: .string)
                                }
                                Button("Read again", action: run.repeatRead)
                            }
                            Text(digest).font(.caption.monospaced()).textSelection(.enabled)
                        } else if !run.running {
                            Text("Incomplete read").foregroundStyle(.secondary)
                        }
                    }
                }
            }.padding(.horizontal, LM.inset).padding(.bottom, LM.inset).frame(maxWidth: 850)
        }
    }
}
