import Foundation
import LazyMountCore

/// Provider identifies a protocol or a named Rclone backend. It never grants
/// permission to launch a process or to use it as APFS backing.
public struct StorageProvider: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public static let smb = Self(rawValue: "smb")
    public static let nfs = Self(rawValue: "nfs")
    public static let webDAV = Self(rawValue: "webdav")
    public static let sftp = Self(rawValue: "sftp")
    public static let s3 = Self(rawValue: "s3")
    public static let local = Self(rawValue: "local")
    public static let rclone = Self(rawValue: "rclone")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var isValid: Bool {
        !rawValue.isEmpty && rawValue.utf8.count <= 64 && rawValue.first != " " &&
            rawValue.last != " " && !rawValue.contains("  ") && rawValue.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 || $0 == 32
            }
    }
}

public enum StorageEngine: String, Codable, CaseIterable, Sendable {
    case netFS, diskImages2, rcloneFUSE, rcloneNFS, nativeNFS, nativeWebDAV

    public var label: String {
        switch self {
        case .netFS: "Apple NetFS"
        case .diskImages2: "DiskImages2"
        case .rcloneFUSE: "Rclone FUSE"
        case .rcloneNFS: "Rclone NFS"
        case .nativeNFS: "Native NFS"
        case .nativeWebDAV: "Native WebDAV"
        }
    }
}

public enum VolumeComposition: String, Codable, Sendable {
    case network, localDiskImage, apfsSparsebundle, encryptedRemote, aggregateRemote
}

public struct CredentialReference: Codable, Equatable, Sendable {
    public let service: String
    public let account: String

    public init(service: String, account: String) {
        self.service = service
        self.account = account
    }

    var isValid: Bool {
        ConfigurationValue.validText(service, maxBytes: 255) &&
            ConfigurationValue.validText(account, maxBytes: 255)
    }
}

/// Nil credential means the existing Internet Password is looked up by
/// host, port, share and account. A generic item is available for explicitly
/// provisioned credentials without changing existing Keychain entries.
public struct SMBProfile: Codable, Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let share: String
    public let account: String
    public let credential: CredentialReference?

    public init(host: String, port: UInt16 = 445, share: String, account: String,
                credential: CredentialReference? = nil) {
        self.host = host
        self.port = port
        self.share = share
        self.account = account
        self.credential = credential
    }

    public var url: URL? {
        var value = URLComponents()
        value.scheme = "smb"
        value.host = host
        if port != 445 { value.port = Int(port) }
        value.path = "/" + share
        guard let url = value.url,
              let verified = URLComponents(url: url, resolvingAgainstBaseURL: false),
              verified.host?.lowercased() == host.lowercased(), verified.path == "/" + share else { return nil }
        return url
    }

    func matches(_ source: String?) -> Bool {
        guard port > 0, ConfigurationValue.validText(host, maxBytes: 255),
              ConfigurationValue.validText(share, maxBytes: 255), !share.contains("/"),
              ConfigurationValue.validText(account, maxBytes: 255),
              credential?.isValid != false, url != nil,
              let source, let flags = URLComponents(string: "smb:" + source),
              flags.host?.lowercased() == host.lowercased(),
              (flags.port ?? 445) == Int(port), flags.path == "/" + share,
              (flags.user ?? "").caseInsensitiveCompare(account) == .orderedSame,
              flags.password == nil || flags.password == "",
              flags.query == nil && flags.fragment == nil else { return false }
        if let credential, SMBCredentialProvisioning.usesManagedNamespace(credential) {
            return SMBCredentialProvisioning.applies(credential, to: self)
        }
        return true
    }
}

public struct RcloneProfile: Codable, Equatable, Sendable {
    public let executable: String
    public let remote: String
    public let configPath: String
    public let cachePath: String
    public let arguments: [String]
    public let reachabilityHint: String?

    public init(executable: String, remote: String, configPath: String, cachePath: String,
                arguments: [String] = [], reachabilityHint: String? = nil) {
        self.executable = executable
        self.remote = remote
        self.configPath = configPath
        self.cachePath = cachePath
        self.arguments = arguments
        self.reachabilityHint = reachabilityHint
    }

    var isValid: Bool {
        guard LocalPath.canonical(executable), LocalPath.canonical(configPath),
              LocalPath.canonical(cachePath), ConfigurationValue.validText(remote, maxBytes: 1024),
              reachabilityHint.map({ ConfigurationValue.validText($0, maxBytes: 255) }) != false,
              let separator = remote.firstIndex(of: ":"),
              ConfigurationValue.validRemoteName(String(remote[..<separator])),
              !remote.contains("://"), !remote.contains("@"), !remote.contains("=") else { return false }
        return RcloneArguments.valid(arguments)
    }
}

public struct StorageProfile: Codable, Equatable, Sendable {
    public let displayName: String
    public let enabled: Bool
    public let autoMount: Bool
    public let checkIntervalSeconds: Int
    public let recoveryIntervalSeconds: Int
    public let engine: StorageEngine
    public let provider: StorageProvider
    public let composition: VolumeComposition
    public let smb: SMBProfile?
    public let rclone: RcloneProfile?

    public init(displayName: String, enabled: Bool = true, autoMount: Bool = true,
                checkIntervalSeconds: Int = 60, recoveryIntervalSeconds: Int = 3600,
                engine: StorageEngine, provider: StorageProvider, composition: VolumeComposition = .network,
                smb: SMBProfile? = nil, rclone: RcloneProfile? = nil) {
        self.displayName = displayName
        self.enabled = enabled
        self.autoMount = autoMount
        self.checkIntervalSeconds = checkIntervalSeconds
        self.recoveryIntervalSeconds = recoveryIntervalSeconds
        self.engine = engine
        self.provider = provider
        self.composition = composition
        self.smb = smb
        self.rclone = rclone
    }

    public func withEnabled(_ enabled: Bool) -> StorageProfile {
        StorageProfile(displayName: displayName, enabled: enabled, autoMount: autoMount,
                       checkIntervalSeconds: checkIntervalSeconds, recoveryIntervalSeconds: recoveryIntervalSeconds,
                       engine: engine, provider: provider, composition: composition, smb: smb, rclone: rclone)
    }

    public func withSMBCredential(_ reference: CredentialReference) -> StorageProfile? {
        guard let smb, SMBCredentialProvisioning.applies(reference, to: smb) else { return nil }
        let updated = SMBProfile(host: smb.host, port: smb.port, share: smb.share, account: smb.account,
                                 credential: reference)
        return StorageProfile(displayName: displayName, enabled: enabled, autoMount: autoMount,
                              checkIntervalSeconds: checkIntervalSeconds, recoveryIntervalSeconds: recoveryIntervalSeconds,
                              engine: engine, provider: provider, composition: composition, smb: updated)
    }

    func matches(_ mount: MountSpec) -> Bool {
        guard ConfigurationValue.validText(displayName, maxBytes: 255), provider.isValid,
              (5...86400).contains(checkIntervalSeconds), (0...604800).contains(recoveryIntervalSeconds)
        else { return false }
        switch mount.backend {
        case .smb:
            return engine == .netFS && provider == .smb && composition == .network &&
                smb?.matches(mount.expectedSource) == true && rclone == nil
        case .apfsImage:
            return engine == .diskImages2 && provider == .local && smb == nil && rclone == nil &&
                (composition == .localDiskImage || composition == .apfsSparsebundle)
        case .rclone:
            return mount.readOnly != true && (engine == .rcloneNFS || engine == .rcloneFUSE) &&
                rclone?.isValid == true && smb == nil &&
                (composition == .network || composition == .aggregateRemote || composition == .encryptedRemote)
        }
    }
}

enum ConfigurationValue {
    static func validText(_ value: String, maxBytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maxBytes &&
            value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    static func validRemoteName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && !value.hasPrefix("-") &&
            value.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) ||
                    $0 == 32 || $0 == 45 || $0 == 46 || $0 == 95
            }
    }
}

/// Mount flags are data, not a way to override the endpoint, cache location,
/// credentials, command, TLS/SSH policy, or destination.
public enum RcloneArguments {
    private static let switches: Set<String> = [
        "--vfs-fast-fingerprint", "--no-checksum", "--no-modtime", "--async-read",
        "--read-only", "--vfs-links"
    ]
    private static let valued: Set<String> = [
        "--vfs-cache-mode", "--vfs-cache-max-size", "--vfs-cache-max-age", "--vfs-cache-min-free-space",
        "--vfs-read-chunk-size", "--vfs-read-chunk-size-limit", "--buffer-size",
        "--dir-cache-time", "--attr-timeout", "--vfs-cache-poll-interval", "--contimeout", "--timeout",
        "--retries", "--low-level-retries", "--vfs-write-back", "--exclude", "--log-level",
        "--vfs-read-ahead", "--vfs-read-chunk-streams", "--transfers", "--bwlimit", "--poll-interval",
        "--vfs-case-insensitive", "--volname"
    ]

    public static func valid(_ arguments: [String]) -> Bool {
        guard arguments.count <= 120 else { return false }
        var index = 0
        while index < arguments.count {
            let item = arguments[index]
            let split = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let option = split.first else { return false }
            let flag = String(option)
            var value: String?
            if switches.contains(flag) {
                if split.count == 2, !["true", "false"].contains(String(split[1]).lowercased()) { return false }
                index += 1
                continue
            }
            guard valued.contains(flag) else { return false }
            if split.count == 2 {
                value = String(split[1])
            } else if index + 1 < arguments.count {
                index += 1
                value = arguments[index]
            }
            guard let value, ConfigurationValue.validText(value, maxBytes: 1024),
                  !value.hasPrefix("--"), valueValid(value, for: flag) else { return false }
            index += 1
        }
        return true
    }

    private static func valueValid(_ value: String, for flag: String) -> Bool {
        switch flag {
        case "--vfs-cache-mode": return ["off", "minimal", "writes", "full"].contains(value)
        case "--log-level": return ["ERROR", "NOTICE", "INFO", "DEBUG"].contains(value.uppercased())
        case "--retries", "--low-level-retries", "--transfers", "--vfs-read-chunk-streams":
            return Int(value).map { (0...1024).contains($0) } ?? false
        case "--vfs-case-insensitive": return ["true", "false"].contains(value.lowercased())
        default: return true
        }
    }
}
