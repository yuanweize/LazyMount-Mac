import Foundation

/// Shell files are read as a restricted data format. Stop before the
/// historical script's execution section and restrict local overrides to
/// assignments, quoted literals, and references to other known settings.
struct LegacySettings {
    private enum Part {
        case text(String), reference(String)
    }

    private static let supported: Set<String> = [
        "SCRIPT_VERSION", "SMB_ENABLED", "SMB_HOST", "SMB_IP", "SMB_SHARE", "SMB_USER", "SMB_PORT",
        "SMB_URL", "SMB_EXPECTED_SOURCE", "SMB_MOUNT_POINT",
        "BUNDLE_PATH", "BUNDLE_VOLUME_NAME", "BUNDLE_VOLUME_UUID", "BUNDLE_CHECK_INTERVAL", "BUNDLE_RECOVERY_COOLDOWN",
        "RCLONE_ENABLED", "RCLONE_BIN", "RCLONE_REMOTE", "RCLONE_MOUNT_POINT", "RCLONE_EXPECTED_SOURCE",
        "RCLONE_CONFIG", "RCLONE_CACHE_DIR", "RCLONE_IP"
    ]

    private static let deprecated: Set<String> = [
        "AUTO_UPDATE_ENABLED", "BUNDLE_MOUNT_ARGS", "BUNDLE_REPAIR_APPROVED_UUID", "LOG_FILE", "LAZYMOUNT_PYTHON"
    ]
    private static let secretKeys: Set<String> = [
        "SMB_PASSWORD", "SMB_PASS", "SMB_PWD", "RCLONE_CONFIG_PASS", "RCLONE_PASSWORD", "RCLONE_PASS", "RCLONE_TOKEN"
    ]

    private var assignments: [String: [Part]] = [:]
    private(set) var mountArguments: [String] = []
    private(set) var generation: Int?
    private var brokenInputs = Set<String>()

    mutating func read(_ file: String, standalone: Bool, issues: inout Set<LegacyMigrationIssue>) {
        var insideFlags = false
        var flags: [String] = []
        func flagTokens(_ line: String) throws -> [String] {
            try Self.tokenize(line).map { parts in
                try parts.map { part in
                    guard case .text(let str) = part else { throw LegacySyntax.invalid }
                    return str
                }.joined()
            }
        }
        for line in file.split(whereSeparator: \.isNewline) {
            let content = line.trimmingCharacters(in: .whitespaces)
            if !standalone, content.hasPrefix("#") {
                if content.contains("END OF USER CONFIGURATION") || content.contains("LOAD EXTERNAL CONFIG") { break }
                if let range = content.range(of: "Version: "),
                   let digit = content[range.upperBound...].first?.wholeNumberValue, (1...3).contains(digit) {
                    generation = digit
                }
            }
            if content.isEmpty || content.hasPrefix("#") { continue }
            if !standalone && !insideFlags && (content.hasPrefix("function ") || content.hasPrefix("exec ")) { break }
            if insideFlags {
                if content == ")" || content.hasPrefix(") #") {
                    mountArguments = flags
                    insideFlags = false
                    continue
                }
                do {
                    flags += try flagTokens(content)
                    if flags.count > 120 { throw LegacySyntax.invalid }
                } catch { issues.insert(.unsupportedSettings); brokenInputs.insert("RCLONE_MOUNT_ARGS") }
                continue
            }
            let assignment = content.hasPrefix("export ") ? String(content.dropFirst(7)) : content
            guard let separator = assignment.firstIndex(of: "=") else {
                if standalone { issues.insert(.unsupportedSettings) }
                continue
            }
            let key = String(assignment[..<separator])
            let raw = String(assignment[assignment.index(after: separator)...])
            if Self.secretKeys.contains(key) {
                if !raw.isEmpty && raw != "\"\"" && raw != "''" { issues.insert(.credentialReview) }
                continue
            }
            if key == "RCLONE_MOUNT_ARGS" {
                if raw == "(" || raw.hasPrefix("( #") {
                    insideFlags = true
                    flags = []
                } else if raw.hasPrefix("("), raw.hasSuffix(")") {
                    do { mountArguments = try flagTokens(String(raw.dropFirst().dropLast())) }
                    catch { issues.insert(.unsupportedSettings); brokenInputs.insert("RCLONE_MOUNT_ARGS") }
                } else {
                    issues.insert(.unsupportedSettings)
                    brokenInputs.insert("RCLONE_MOUNT_ARGS")
                }
                continue
            }
            if Self.deprecated.contains(key) { continue }
            guard Self.supported.contains(key) else {
                if standalone { issues.insert(.unsupportedSettings) }
                continue
            }
            // Known historical defaults are recognized as syntax markers
            // only. Never invoke a shell or resolve through its environment.
            if key == "RCLONE_BIN" && raw == "\"$(command -v rclone || true)\"" {
                assignments.removeValue(forKey: key)
                brokenInputs.remove(key)
                continue
            }
            do {
                let words = try Self.tokenize(raw)
                guard words.count <= 1 else { throw LegacySyntax.invalid }
                assignments[key] = words.first ?? [.text("")]
                brokenInputs.remove(key)
                if key == "SCRIPT_VERSION", case .text(let version) = words.first?.first,
                   let digit = version.first?.wholeNumberValue, (1...3).contains(digit) {
                    generation = digit
                }
            } catch {
                issues.insert(.unsupportedSettings)
                assignments.removeValue(forKey: key)
                brokenInputs.insert(key)
            }
        }
        if insideFlags {
            issues.insert(.unsupportedSettings)
            brokenInputs.insert("RCLONE_MOUNT_ARGS")
        }
    }

    func resolve(home: String, issues: inout Set<LegacyMigrationIssue>) -> [String: String] {
        var values = ["HOME": home]
        var visited = Set<String>()
        func resolveValue(_ key: String) throws -> String {
            if let cached = values[key] { return cached }
            // Synthetic SMB_MOUNT_POINT describes an established historical
            // convention, and allows standalone overrides to reference it.
            if key == "SMB_MOUNT_POINT", assignments[key] == nil, !brokenInputs.contains(key) {
                return "/Volumes/" + (try resolveValue("SMB_SHARE"))
            }
            guard let parts = assignments[key], visited.insert(key).inserted else { throw LegacySyntax.invalid }
            defer { visited.remove(key) }
            var value = ""
            for part in parts {
                switch part {
                case .text(let text): value += text
                case .reference(let reference): value += try resolveValue(reference)
                }
                guard value.utf8.count <= 4096 else { throw LegacySyntax.invalid }
            }
            values[key] = value
            return value
        }
        for key in assignments.keys {
            do { _ = try resolveValue(key) }
            catch { issues.insert(.unsupportedSettings) }
        }
        // An unquoted command encountered in a relevant override invalidates
        // that profile's draft instead of falling back to an older value.
        let invalid = brokenInputs.union(Set(assignments.keys.filter { values[$0] == nil }))
        if invalid.contains(where: { $0.hasPrefix("RCLONE_") }) { values.removeValue(forKey: "RCLONE_REMOTE") }
        if invalid.contains(where: { $0.hasPrefix("BUNDLE_") }) { values.removeValue(forKey: "BUNDLE_PATH") }
        if invalid.contains(where: { $0.hasPrefix("SMB_") }) {
            for key in values.keys.filter({ $0.hasPrefix("SMB_") }) { values.removeValue(forKey: key) }
        }
        return values
    }

    private enum LegacySyntax: Error { case invalid }
    private enum Quote { case single, double }

    private static func tokenize(_ input: String) throws -> [[Part]] {
        let chars = Array(input)
        var words: [[Part]] = []
        var parts: [Part] = []
        var text = ""
        var hasWord = false
        var quote: Quote?
        var index = 0
        func addText() {
            if !text.isEmpty { parts.append(.text(text)); text = "" }
        }
        func addWord() {
            if hasWord {
                addText()
                words.append(parts)
                parts = []
                hasWord = false
            }
        }
        while index < chars.count {
            let char = chars[index]
            index += 1
            if quote == nil, char == "#", !hasWord { break }
            if quote == nil, char.isWhitespace { addWord(); continue }
            hasWord = true
            if char == "'" && quote != .double { quote = quote == .single ? nil : .single; continue }
            if char == "\"" && quote != .single { quote = quote == .double ? nil : .double; continue }
            if char == "\\" && quote != .single {
                guard index < chars.count else { throw LegacySyntax.invalid }
                let escaped = chars[index]
                if quote == .double && !["$", "\"", "\\", "`"].contains(escaped) { text.append(char); continue }
                text.append(escaped)
                index += 1
                continue
            }
            if quote != .single, char == "`" { throw LegacySyntax.invalid }
            if quote == nil, [";", "|", "&", "<", ">", "(", ")", "*", "?", "~", "[", "]"].contains(char) {
                throw LegacySyntax.invalid
            }
            if char == "$" && quote != .single {
                let braced = index < chars.count && chars[index] == "{"
                if braced { index += 1 }
                let start = index
                while index < chars.count, chars[index].isASCII,
                      chars[index].isLetter || chars[index].isNumber || chars[index] == "_" {
                    index += 1
                }
                let name = String(chars[start..<index])
                guard name == "HOME" || supported.contains(name) else { throw LegacySyntax.invalid }
                if braced {
                    guard index < chars.count, chars[index] == "}" else { throw LegacySyntax.invalid }
                    index += 1
                }
                addText()
                parts.append(.reference(name))
                continue
            }
            guard !char.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw LegacySyntax.invalid }
            text.append(char)
        }
        guard quote == nil else { throw LegacySyntax.invalid }
        addWord()
        return words
    }
}
