import Foundation

public enum ProviderFieldKind: String, Codable, Sendable {
    case text, toggle, integer, decimal, duration, byteCount, choices, textList, endpoint, path, secret
}

public struct ProviderFieldChoice: Codable, Equatable, Sendable {
    public let value: String
    public let label: String
}

public struct ProviderField: Codable, Equatable, Sendable, Identifiable {
    public let name: String
    public let help: String
    public let kind: ProviderFieldKind
    public let isRequired: Bool
    public let isAdvanced: Bool
    public let choices: [ProviderFieldChoice]
    public let appliesTo: [String]
    public let excludesVariants: Bool
    public let allowsCustomValue: Bool

    public var id: String { name + ":" + appliesTo.joined(separator: ",") }
    public var label: String {
        name.replacingOccurrences(of: "_", with: " ").capitalized
    }

    /// This only validates form data. Catalog entries never construct an
    /// invocation or authorize changing an Rclone configuration file.
    public func accepts(_ value: String) -> Bool {
        if value.isEmpty { return !isRequired }
        guard ConfigurationValue.validText(value, maxBytes: 4096) else { return false }
        switch kind {
        case .toggle: return ["true", "false"].contains(value.lowercased())
        case .integer: return Int64(value) != nil
        case .decimal: return Double(value)?.isFinite == true
        case .choices: return allowsCustomValue || choices.contains { $0.value == value }
        case .endpoint:
            guard let url = URLComponents(string: value),
                  let host = url.host, !host.isEmpty, url.user == nil,
                  url.password == nil, url.fragment == nil, url.query == nil else { return false }
            return url.scheme?.lowercased() == "https"
        case .duration, .byteCount:
            // Rclone owns the complete domain grammar. Bound the text and
            // reject executable/path-like syntax; this is a draft only.
            return value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 46 || $0 == 45
            }
        case .text, .textList, .path, .secret: return true
        }
    }

    func visible(for variant: String?) -> Bool {
        guard !appliesTo.isEmpty else { return true }
        guard let variant else { return false }
        return appliesTo.contains(variant) != excludesVariants
    }
}

public struct ProviderDefinition: Codable, Equatable, Sendable, Identifiable {
    public let provider: StorageProvider
    public let displayName: String
    public let hidden: Bool
    private let options: [ProviderField]

    public var id: String { provider.rawValue }

    init(provider: StorageProvider, displayName: String, hidden: Bool, options: [ProviderField]) {
        self.provider = provider
        self.displayName = displayName
        self.hidden = hidden
        self.options = options
    }

    public func fields(advanced: Bool, variant: String? = nil) -> [ProviderField] {
        options.filter { (advanced || !$0.isAdvanced) && $0.visible(for: variant) }
    }
}

public enum ProviderCatalogError: Error, Equatable { case unavailable, rejectedSchema, timedOut }

public struct RcloneProviderCatalog: Sendable {
    public let definitions: [ProviderDefinition]

    public subscript(_ provider: StorageProvider) -> ProviderDefinition? {
        definitions.first { $0.provider == provider }
    }

    /// Reads the provider schema from the installed executable. The invocation
    /// uses fixed arguments and a clean environment with no remote credentials.
    public static func discover(executable: String? = nil) async throws -> RcloneProviderCatalog {
        let requested: String?
        if let executable { requested = executable }
        else { requested = try await RcloneDependencies.discover().first?.executable }
        guard let requested, let target = RcloneDependencies.canonicalExecutable(requested) else {
            throw ProviderCatalogError.unavailable
        }
        let lifetime = ReadOnlyLifetime()
        let results = AsyncStream<Result<RcloneProviderCatalog, any Error>>(bufferingPolicy: .bufferingOldest(1)) { output in
            let timer = Task.detached {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                output.yield(.failure(ProviderCatalogError.timedOut))
                output.finish()
                lifetime.stop()
            }
            output.onTermination = { @Sendable reason in
                if case .cancelled = reason { lifetime.stop() }
            }
            DispatchQueue.global(qos: .utility).async {
                let result = Result {
                    let schema = try ToolProcess.run(target, ["config", "providers", "--config", "/dev/null"],
                                                     lifetime: lifetime)
                    guard schema.status == 0 else { throw ProviderCatalogError.unavailable }
                    return try decode(schema.stdout)
                }
                timer.cancel()
                output.yield(result)
                output.finish()
            }
        }
        for await result in results { return try result.get() }
        throw CancellationError()
    }

    public static func decode(_ data: Data) throws -> RcloneProviderCatalog {
        guard data.count <= 8 * 1024 * 1024 else { throw ProviderCatalogError.rejectedSchema }
        let definitions: [RawProvider]
        do { definitions = try JSONDecoder().decode([RawProvider].self, from: data) }
        catch { throw ProviderCatalogError.rejectedSchema }
        guard (1...256).contains(definitions.count) else { throw ProviderCatalogError.rejectedSchema }
        var keys = Set<String>()
        let validated = try definitions.map { item in
            let provider = StorageProvider(rawValue: item.Name)
            guard provider.isValid, keys.insert(provider.rawValue).inserted,
                  ConfigurationValue.validText(item.Description, maxBytes: 2048),
                  item.Options.count <= 256 else { throw ProviderCatalogError.rejectedSchema }
            let options = try item.Options.compactMap { try field($0) }
            guard Set(options.map(\.id)).count == options.count else { throw ProviderCatalogError.rejectedSchema }
            let heading = item.Description.components(separatedBy: " including ").first ?? item.Description
            return ProviderDefinition(provider: provider, displayName: String(heading.prefix(96)), hidden: item.Hide,
                                      options: options)
        }
        return RcloneProviderCatalog(definitions: validated.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        })
    }

    private struct RawProvider: Decodable {
        let Name: String
        let Description: String
        let Hide: Bool
        let Options: [RawOption]
    }

    private struct RawOption: Decodable {
        struct Example: Decodable {
            let Value: String
            let Help: String
        }
        let Name: String
        let Help: String
        let `Type`: String
        let Required: Bool
        let IsPassword: Bool
        let Sensitive: Bool
        let Hide: Int
        let Advanced: Bool
        let Exclusive: Bool
        let Examples: [Example]?
        let Provider: String?
    }

    private static let restrictedFields: Set<String> = [
        "ssh", "ssh_command", "server_command", "set_modtime", "no_check_certificate", "no_check_host_key",
        "disable_http2", "disable_tls", "allow_insecure", "insecure", "no_tls", "no_check_bucket",
        "password_command", "password_command_args", "config_password", "client_credentials",
        "headers", "auth_proxy", "proxy", "key_pem", "service_account_credentials",
        "token", "token_url", "auth_url", "client_secret", "listen_addr", "rc_addr"
    ]

    private static func field(_ option: RawOption) throws -> ProviderField? {
        guard ConfigurationValue.validText(option.Name, maxBytes: 96), option.Name.utf8.allSatisfy({
            (97...122).contains($0) || (48...57).contains($0) || $0 == 95
        }), (0...3).contains(option.Hide), option.Help.utf8.count <= 8192,
           (option.Examples?.count ?? 0) <= 512 else { throw ProviderCatalogError.rejectedSchema }
        guard option.Hide == 0, !restrictedFields.contains(option.Name) else { return nil }
        let secret = option.IsPassword || option.Sensitive
        let choices: [ProviderFieldChoice] = secret ? [] : try (option.Examples ?? []).map { sample in
            guard (sample.Value.isEmpty || ConfigurationValue.validText(sample.Value, maxBytes: 1024)),
                  sample.Help.utf8.count <= 2048
            else { throw ProviderCatalogError.rejectedSchema }
            let help = sample.Help.split(whereSeparator: \.isNewline).first.map(String.init) ?? sample.Value
            return ProviderFieldChoice(value: sample.Value, label: help)
        }
        let kind: ProviderFieldKind
        if secret { kind = .secret }
        else if !choices.isEmpty { kind = .choices }
        else if ["url", "endpoint", "base_url"].contains(option.Name) { kind = .endpoint }
        else if ["key_file", "known_hosts_file", "service_account_file"].contains(option.Name) { kind = .path }
        else {
            switch option.Type {
            case "bool", "Tristate": kind = .toggle
            case "int", "Bits": kind = .integer
            case "float", "float64": kind = .decimal
            case "Duration": kind = .duration
            case "SizeSuffix": kind = .byteCount
            case "CommaSepList", "SpaceSepList", "stringArray": kind = .textList
            default: kind = .text
            }
        }
        let condition = option.Provider ?? ""
        let negated = condition.hasPrefix("!")
        let variants = (negated ? String(condition.dropFirst()) : condition).split(separator: ",").map(String.init)
        guard variants.count <= 100, variants.allSatisfy({ ConfigurationValue.validText($0, maxBytes: 96) })
        else { throw ProviderCatalogError.rejectedSchema }
        return ProviderField(name: option.Name, help: option.Help.split(whereSeparator: \.isNewline)
            .first.map(String.init) ?? "", kind: kind, isRequired: option.Required, isAdvanced: option.Advanced,
            choices: choices, appliesTo: variants, excludesVariants: negated, allowsCustomValue: !option.Exclusive)
    }
}
