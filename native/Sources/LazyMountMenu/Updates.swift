import SwiftUI
import CryptoKit

@MainActor final class Releases: ObservableObject {
    static let shared = Releases()
    static let home = URL(string: "https://github.com/yuanweize/LazyMount-Mac")!
    struct Release: Decodable {
        let tag_name: String
        let body: String?
        let assets: [Asset]
        struct Asset: Decodable { let name: String; let size: Int; let digest: String? }
    }
    @Published var package: (URL, String, String)?
    @Published var current: Release?
    @Published var busy = false
    @Published var fraction: Double?
    @Published var problem = ""
    private var timer: Task<Void, Never>?
    var installed: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0" }

    nonisolated static func newer(_ tag: String, than installed: String) -> Bool {
        guard tag.hasPrefix("v") else { return false }
        func components(_ value: String) -> [Int]? {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            let parsed = parts.compactMap { Int($0) }
            guard parsed.count == 3, parsed.allSatisfy({ $0 >= 0 }),
                  parsed.map(String.init).joined(separator: ".") == value else { return nil }
            return parsed
        }
        guard let next = components(String(tag.dropFirst())), let old = components(installed) else { return false }
        return old.lexicographicallyPrecedes(next)
    }

    func schedule() {
        timer?.cancel()
        timer = Task {
            let defaults = UserDefaults.standard
            while !Task.isCancelled, defaults.bool(forKey: "checkReleases") {
                let remaining = defaults.double(forKey: "lastReleaseCheck") + 86400 - Date().timeIntervalSince1970
                if remaining <= 0 && !busy { await check() }
                do { try await Task.sleep(for: .seconds(min(86400, max(600, remaining)))) } catch { return }
            }
        }
    }

    func check() async {
        guard !busy else { return }
        busy = true
        problem = ""
        defer { busy = false }
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/yuanweize/LazyMount-Mac/releases/latest")!)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            current = try JSONDecoder().decode(Release.self, from: data)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastReleaseCheck")
        } catch { problem = error.localizedDescription }
    }

    private nonisolated static func fetch(_ url: URL, asset: Release.Asset, digest: String,
                                         progress: @MainActor @Sendable (Double) -> Void) async throws -> Data {
        let (bytes, response) = try await URLSession.shared.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var data = Data()
        data.reserveCapacity(asset.size)
        for try await byte in bytes {
            guard data.count < asset.size else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
            if data.count % 65536 == 0 { await progress(Double(data.count) / Double(asset.size)) }
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard asset.size == data.count, digest == "sha256:" + hash else { throw URLError(.cannotDecodeRawData) }
        return data
    }

    var canRollback: Bool {
        FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Applications/.lazymount-rollback")
    }

    func install(rollback: Bool) async {
        guard !busy, rollback || package != nil,
              let helper = Bundle.main.url(forResource: "install-runtime", withExtension: "py"),
              Bundle.main.bundlePath == NSHomeDirectory() + "/Applications/LazyMount.app"
        else { problem = POSIXError(.ENOENT).localizedDescription; return }
        let args = rollback ? ["rollback", "-", "-"] : [package!.0.path, package!.1, package!.2]
        busy = true
        problem = ""
        defer { busy = false }
        do {
            let ready = try await Task.detached {
                let process = Process(), output = Pipe(), input = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = ["-I", helper.path, "update"] + args
                process.standardInput = input
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let result = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                guard result == "ready\n" else { return false }
                try input.fileHandleForWriting.write(contentsOf: Data("install\n".utf8))
                return true
            }.value
            if ready { NSApp.terminate(nil) }
            else { problem = String(localized: "Check the signing identity and idle service before installing.") }
        } catch { problem = error.localizedDescription }
    }

    func download(_ release: Release) async {
        guard !busy, Self.newer(release.tag_name, than: installed) else { return }
        busy = true
        problem = ""
        fraction = 0
        defer { busy = false; fraction = nil }
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let name = "LazyMount-\(release.tag_name.dropFirst())-\(arch).zip"
        do {
            guard let asset = release.assets.first(where: { $0.name == name }), let digest = asset.digest,
                  asset.size > 0, asset.size <= 100_000_000 else { throw URLError(.cannotDecodeContentData) }
            let url = Self.home.appendingPathComponent("releases/download/\(release.tag_name)/\(name)")
            let data = try await Self.fetch(url, asset: asset, digest: digest) { [weak self] in self?.fraction = $0 }
            let target = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil,
                                                     create: true).appendingPathComponent(name)
            try data.write(to: target, options: .withoutOverwriting)
            package = (target, release.tag_name, digest)
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } catch { problem = error.localizedDescription }
    }
}

struct UpdatePanel: View {
    @ObservedObject var releases = Releases.shared
    @AppStorage("checkReleases") private var automatic = false
    var body: some View {
        GroupCard(title: "Updates", symbol: "arrow.down.circle") {
            Toggle("Check GitHub daily", isOn: $automatic).onChange(of: automatic) { _ in releases.schedule() }
            Button("Check for updates") { Task { await releases.check() } }.disabled(releases.busy)
            if let release = releases.current {
                LabeledContent("GitHub", value: release.tag_name)
                if Releases.newer(release.tag_name, than: releases.installed) {
                    if releases.package?.1 == release.tag_name {
                        Button("Install and restart") { Task { await releases.install(rollback: false) } }.disabled(releases.busy)
                    } else {
                        Button("Download") { Task { await releases.download(release) } }.disabled(releases.busy)
                    }
                    Text("Installation requires a matching signing identity.").foregroundStyle(.secondary)
                } else { Text("Up to date") }
                if let body = release.body { Text(verbatim: body).textSelection(.enabled) }
            }
            if releases.canRollback {
                Button("Restore previous version") { Task { await releases.install(rollback: true) } }.disabled(releases.busy)
            }
            if let progress = releases.fraction { ProgressView(value: progress) }
            if !releases.problem.isEmpty { Text(verbatim: releases.problem).foregroundStyle(.orange) }
        }
    }
}
