import CryptoKit
import Darwin
import Foundation

public struct RcloneInstallation: Codable, Equatable, Identifiable, Sendable {
    public enum Origin: String, Codable, Sendable {
        case homebrew, macPortsPrefix, officialRelease, legacyPrivate, userSelected, unknown
    }

    public var id: String { entry }
    public let entry: String
    public let executable: String
    public let version: String
    public let architecture: String
    public let origin: Origin
    public let hasNFSMount: Bool
    public let hasFUSEMount: Bool
    public let hasProtectedRCFlags: Bool

    public func supports(_ engine: StorageEngine) -> Bool {
        hasProtectedRCFlags && ((engine == .rcloneNFS && hasNFSMount) || (engine == .rcloneFUSE && hasFUSEMount))
    }

    fileprivate static func versionComponents(_ version: String) -> [Int] {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let digits = parts.compactMap { Int($0) }
        return parts.count == 3 && digits.count == 3 && digits.allSatisfy({ $0 >= 0 }) ? digits : []
    }
}

public enum SharedDependencyError: Error, Equatable, Sendable {
    case unavailable, timedOut, incompatible, downloadRejected, checksumMismatch, unsafeDestination, destinationOccupied
}

/// Discovers shared executables on demand. A command in the help listing
/// proves it was compiled in; it does not attest the installed FUSE library.
public enum RcloneDependencies {
    public static func discover(preferredPath: String? = nil) async throws -> [RcloneInstallation] {
        let home = NSHomeDirectory()
        var candidates = [
            "/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/opt/local/bin/rclone", home + "/.local/bin/rclone"
        ]
        if let preferredPath { candidates.insert(preferredPath, at: 0) }
        let inherited = ProcessInfo.processInfo.environment["PATH"] ?? ""
        candidates += inherited.split(separator: ":").prefix(32).map { String($0) + "/rclone" }
        let privateRoot = home + "/Library/Application Support/"
        candidates += ["LazyMount Native", "LazyMount"].flatMap { folder in
            [privateRoot + folder + "/bin/rclone", privateRoot + folder + "/rclone"]
        }
        var seen = Set<String>()
        var installations: [RcloneInstallation] = []
        for candidate in candidates {
            try Task.checkCancellation()
            guard let executable = canonicalExecutable(candidate), seen.insert(executable).inserted else { continue }
            if let result = try? await inspect(candidate, selected: candidate == preferredPath) {
                installations.append(result)
            }
        }
        return installations
    }

    public static func inspect(_ path: String, selected: Bool = false) async throws -> RcloneInstallation {
        let entry = stableEntry(path)
        guard let executable = canonicalExecutable(entry), let before = identity(executable)
        else { throw SharedDependencyError.unavailable }
        let lifetime = ReadOnlyLifetime()
        let results = AsyncStream<Result<RcloneInstallation, any Error>>(bufferingPolicy: .bufferingOldest(1)) { output in
            let timer = Task.detached {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                output.yield(.failure(SharedDependencyError.timedOut))
                output.finish()
                lifetime.stop()
            }
            output.onTermination = { @Sendable reason in
                if case .cancelled = reason { lifetime.stop() }
            }
            DispatchQueue.global(qos: .utility).async {
                let result = Result {
                    let version = try ToolProcess.run(executable, ["version", "--config", "/dev/null"], lifetime: lifetime)
                    let help = try ToolProcess.run(executable, ["help", "--config", "/dev/null"], lifetime: lifetime)
                    let rc = try ToolProcess.run(executable, ["help", "flags", "--group", "RC", "--config", "/dev/null"],
                                                 lifetime: lifetime)
                    guard version.status == 0, help.status == 0, canonicalExecutable(entry) == executable,
                          identity(executable) == before else { throw SharedDependencyError.incompatible }
                    return try decode(entry: entry, executable: executable, version: version.stdout, help: help.stdout,
                                      rc: rc.status == 0 ? rc.stdout : Data(), selected: selected)
                }
                timer.cancel()
                output.yield(result)
                output.finish()
            }
        }
        for await result in results { return try result.get() }
        throw CancellationError()
    }

    static func canonicalExecutable(_ path: String) -> String? {
        guard LocalPath.canonical(path), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let executable = String(cString: resolved)
        var info = stat()
        guard lstat(executable, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid() || info.st_uid == 0, info.st_mode & 0o6022 == 0,
              access(executable, X_OK) == 0 else { return nil }
        return executable
    }

    static func stableEntry(_ path: String) -> String {
        for prefix in ["/opt/homebrew", "/usr/local"] where path.hasPrefix(prefix + "/Cellar/rclone/") {
            let entry = prefix + "/bin/rclone"
            if let result = canonicalExecutable(entry), result.hasPrefix(prefix + "/Cellar/rclone/") {
                return entry
            }
        }
        return path
    }

    struct ExecutableIdentity: Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let changeSeconds: Int
        let changeNanoseconds: Int
    }

    static func identity(_ canonical: String) -> ExecutableIdentity? {
        var info = stat()
        guard canonicalExecutable(canonical) == canonical, lstat(canonical, &info) == 0 else { return nil }
        return ExecutableIdentity(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                                  changeSeconds: info.st_ctimespec.tv_sec, changeNanoseconds: info.st_ctimespec.tv_nsec)
    }

    static func decode(entry: String? = nil, executable: String, version: Data, help: Data, rc: Data,
                       selected: Bool) throws -> RcloneInstallation {
        let lines = String(decoding: version, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let first = lines.first, first.hasPrefix("rclone v"), lines.contains("- os/type: darwin"),
              let arch = lines.first(where: { $0.hasPrefix("- os/arch: ") })?
                .split(whereSeparator: \.isWhitespace).dropFirst(2).first,
              ["arm64", "amd64"].contains(arch) else { throw SharedDependencyError.incompatible }
        let release = String(first.dropFirst("rclone v".count))
        guard !RcloneInstallation.versionComponents(release).isEmpty else { throw SharedDependencyError.incompatible }
        let commands = String(decoding: help, as: UTF8.self).split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("  ") && !$0.hasPrefix("   ") }
            .compactMap { $0.split(whereSeparator: \.isWhitespace).first }
        let flags = Set(String(decoding: rc, as: UTF8.self).split(whereSeparator: \.isNewline)
            .compactMap { $0.split(whereSeparator: \.isWhitespace).first })
        let origin: RcloneInstallation.Origin
        if executable.hasPrefix("/opt/homebrew/Cellar/rclone/") || executable.hasPrefix("/usr/local/Cellar/rclone/") {
            origin = .homebrew
        } else if executable == "/opt/local/bin/rclone" {
            origin = .macPortsPrefix
        } else if executable.hasPrefix(NSHomeDirectory() + "/Library/Application Support/LazyMount Native/") ||
                  executable.hasPrefix(NSHomeDirectory() + "/Library/Application Support/LazyMount/") {
            origin = .legacyPrivate
        } else if let expected = Release.binaryDigest[String(arch)], release == Release.version,
                  (try? Release.sha256(URL(fileURLWithPath: executable))) == expected {
            origin = .officialRelease
        } else {
            origin = selected ? .userSelected : .unknown
        }
        return RcloneInstallation(entry: entry ?? executable, executable: executable, version: release, architecture: String(arch),
                                  origin: origin, hasNFSMount: commands.contains("nfsmount"),
                                  hasFUSEMount: commands.contains("mount"),
                                  hasProtectedRCFlags: ["--rc", "--rc-addr", "--rc-htpasswd"].allSatisfy(flags.contains))
    }

    /// Downloads a fixed vendor release only after the user requested an
    /// install and no compatible shared executable could be reused.
    public enum InstallLocation: Sendable { case system, user }

    public static func installForNFS(at location: InstallLocation,
                                    progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> RcloneInstallation {
        if let existing = try await discover().first(where: { $0.supports(.rcloneNFS) }) { return existing }
        let shared = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        let destination: URL
        if location == .system {
            destination = shared
        } else {
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            let homeFD = try LocalPath.openDirectory(home.path)
            defer { close(homeFD) }
            let local = try ensureDirectory(".local", in: homeFD)
            defer { close(local) }
            let bin = try ensureDirectory("bin", in: local)
            close(bin)
            destination = home.appendingPathComponent(".local/bin", isDirectory: true)
        }
        let fd = try installDirectory(destination)
        defer { close(fd) }
        if try destinationOccupied(fd) { throw SharedDependencyError.destinationOccupied }

        let url = Release.download
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let limits = ReleaseDownload(progress: progress)
        let (file, response) = try await session.download(from: url, delegate: limits)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
            throw SharedDependencyError.downloadRejected
        }
        return try await installVerifiedArchive(file, in: destination)
    }

    private final class ReleaseDownload: NSObject, URLSessionDownloadDelegate, Sendable {
        private let progress: @Sendable (Double) -> Void

        init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard totalBytesWritten <= Release.maximumArchiveBytes,
                  totalBytesExpectedToWrite <= Release.maximumArchiveBytes else {
                downloadTask.cancel()
                return
            }
            if totalBytesExpectedToWrite > 0 {
                progress(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func installVerifiedArchive(_ archive: URL, in directory: URL) async throws -> RcloneInstallation {
        let destination = try installDirectory(directory)
        defer { close(destination) }
        guard try !destinationOccupied(destination) else { throw SharedDependencyError.destinationOccupied }
        let verified = try await Task.detached(priority: .utility) {
            let values = try archive.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize, size > 0, size <= Release.maximumArchiveBytes else {
                throw SharedDependencyError.downloadRejected
            }
            // Staging is on the destination filesystem. Verify the staged
            // bytes themselves before handing them to the extractor.
            var template = Array((directory.path + "/.lazymount-rclone.XXXXXX").utf8CString)
            guard let path = mkdtemp(&template) else { throw LocalPath.error() }
            let root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
            do {
                let zip = root.appendingPathComponent("vendor.zip")
                try FileManager.default.copyItem(at: archive, to: zip)
                guard try Release.sha256(zip) == Release.digest else { throw SharedDependencyError.checksumMismatch }
                let extract = try ToolProcess.run("/usr/bin/ditto", ["-x", "-k", zip.path, root.path])
                let executable = root.appendingPathComponent(Release.basename + "/rclone")
                guard extract.status == 0, canonicalExecutable(executable.path) == executable.path else {
                    throw SharedDependencyError.downloadRejected
                }
                return (root, executable)
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }.value
        defer { try? FileManager.default.removeItem(at: verified.0) }
        try Task.checkCancellation()
        let binary = try await inspect(verified.1.path)
        guard binary.version == Release.version, binary.architecture == Release.architecture,
              binary.origin == .officialRelease, binary.supports(.rcloneNFS) else {
            throw SharedDependencyError.incompatible
        }
        let payload = open(verified.1.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard payload >= 0 else { throw LocalPath.error() }
        defer { close(payload) }
        guard fsync(payload) == 0 else { throw LocalPath.error() }
        guard linkat(AT_FDCWD, verified.1.path, destination, "rclone", 0) == 0 else {
            if errno == EEXIST { throw SharedDependencyError.destinationOccupied }
            throw LocalPath.error()
        }
        guard fsync(destination) == 0 else { throw LocalPath.error() }
        let installedPath = directory.appendingPathComponent("rclone").path
        return RcloneInstallation(entry: installedPath, executable: installedPath, version: binary.version,
                                  architecture: binary.architecture, origin: binary.origin,
                                  hasNFSMount: binary.hasNFSMount, hasFUSEMount: binary.hasFUSEMount,
                                  hasProtectedRCFlags: binary.hasProtectedRCFlags)
    }

    private static func installDirectory(_ url: URL) throws -> Int32 {
        let fd = try LocalPath.openDirectory(url.path)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == 0 || info.st_uid == getuid(),
              info.st_mode & 0o022 == 0, faccessat(fd, ".", W_OK, 0) == 0 else {
            close(fd)
            throw SharedDependencyError.unsafeDestination
        }
        return fd
    }

    private static func ensureDirectory(_ name: String, in parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o755) != 0 && errno != EEXIST { throw LocalPath.error() }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalPath.error() }
        guard LocalPath.ownedDirectory(fd) else { close(fd); throw SharedDependencyError.unsafeDestination }
        return fd
    }

    private static func destinationOccupied(_ directory: Int32) throws -> Bool {
        var info = stat()
        if fstatat(directory, "rclone", &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw LocalPath.error() }
        return false
    }

    // Archive pins are taken from the vendor's OpenPGP-signed SHA256SUMS.
    // The verified release and signer fingerprint are recorded in the ADR.
    enum Release {
        static let version = "1.72.1"
        static let maximumArchiveBytes = 128 * 1024 * 1024
        #if arch(arm64)
        static let architecture = "arm64"
        #else
        static let architecture = "amd64"
        #endif
        static let basename = "rclone-v\(version)-osx-\(architecture)"
        static var download: URL { URL(string: "https://downloads.rclone.org/v\(version)/\(basename).zip")! }
        static var digest: String {
            architecture == "arm64" ? "2a2fa94f66b90bfcdab8100011260dad7e1d59d67e6c2f80a251cd9e5f80ce05" :
                "c349fd4c584374af58fc2c71f55a768e86aaebfc5924c36967db896e205e8058"
        }

        static let binaryDigest = [
            "arm64": "1763172fcc89d19cd221571825e210c8b6a676a3ad3ffde05def03d6800aaf08",
            "amd64": "447e3366d6eb0b9aed13b4fdb8585a6406f227be2932c87a43c41b2c94cf442d"
        ]

        static func sha256(_ file: URL) throws -> String {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hasher = SHA256()
            var count = 0
            while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                count += data.count
                guard count <= 256 * 1024 * 1024 else { throw SharedDependencyError.downloadRejected }
                hasher.update(data: data)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}
