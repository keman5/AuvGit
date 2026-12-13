import Foundation
import GitCore

struct AICommitMessagePreferences {
    enum Language: String, CaseIterable {
        case automatic, chinese, english
        var label: String {
            switch self {
            case .automatic: "Automatic"
            case .chinese: "Simplified Chinese"
            case .english: "English"
            }
        }
    }

    enum Format: String, CaseIterable {
        case automatic, plain, custom
        var label: String {
            switch self {
            case .automatic: "Detect repository convention"
            case .plain: "Plain message"
            case .custom: "Custom template"
            }
        }
    }

    var language: Language
    var format: Format
    var template: String

    init(defaults: UserDefaults = .standard) {
        let settings = SettingsStore(defaults: defaults)
        language = Language(rawValue: settings.value(for: SettingsKeys.aiCommitMessageLanguage)) ?? .automatic
        format = Format(rawValue: settings.value(for: SettingsKeys.aiCommitMessageFormat)) ?? .automatic
        template = settings.value(for: SettingsKeys.aiCommitMessageTemplate)
    }

    func save(defaults: UserDefaults = .standard) {
        let settings = SettingsStore(defaults: defaults)
        settings.set(language.rawValue, for: SettingsKeys.aiCommitMessageLanguage)
        settings.set(format.rawValue, for: SettingsKeys.aiCommitMessageFormat)
        settings.set(template, for: SettingsKeys.aiCommitMessageTemplate)
    }
}

struct AICommitTemplate {
    // Regex is not Sendable; build it on use instead of sharing static state.
    private static var token: Regex<Substring> { #/\$[0-9]+|\$\$|\\n/# }
    private let source: String
    let usesType: Bool

    init?(_ source: String) {
        guard source.utf8.count <= 2_000, !source.contains("\0") else { return nil }
        let tokens = source.matches(of: Self.token).map { String($0.output) }
        guard tokens.contains("$1"), tokens.allSatisfy({ ["$0", "$1", "$2", "$$", #"\n"#].contains($0) }) else { return nil }
        self.source = source
        usesType = tokens.contains("$0")
    }

    func render(type: String, subject: String, body: String) -> String {
        source.replacing(Self.token) { match in
            switch match.output {
            case "$0": type
            case "$1": subject
            case "$2": body
            case "$$": "$"
            default: "\n"
            }
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Read only static settings. Commitlint plugins, shared modules and hooks are resolved by the repository at commit time.
struct AICommitConvention {
    static let types = ["build", "chore", "ci", "docs", "feat", "fix", "perf", "refactor", "revert", "style", "test"]
    static var typePattern: Regex<Substring> { #/[A-Za-z][A-Za-z0-9_-]{0,31}/# }
    private static var header: Regex<(Substring, Substring)> { #/^([A-Za-z][A-Za-z0-9_-]{0,31})(?:\([^)\r\n]+\))?!?: \S/# }
    private static let configNames = [
        ".commitlintrc", ".commitlintrc.json", ".commitlintrc.yaml", ".commitlintrc.yml",
        ".commitlintrc.js", ".commitlintrc.cjs", ".commitlintrc.mjs", ".commitlintrc.ts",
        "commitlint.config.js", "commitlint.config.cjs", "commitlint.config.mjs",
        "commitlint.config.ts", "commitlint.config.cts", "commitlint.config.mts"
    ]

    var allowedTypes: [String] = Self.types
    var headerLimit: Int? = 100
    var forbidSubjectPeriod = true

    static func detect(in repository: GitRepository) async -> Self? {
        if let config = readConfig(at: repository.url) { return config }
        let result = try? await repository.aiCommitRead(["log", "-12", "--format=%s", "HEAD", "--"], maximumBytes: 64_000)
        guard let result else { return nil }
        let subjects = result.split(separator: "\n").filter { !$0.hasPrefix("Merge ") && !$0.hasPrefix("Revert \"") }
        let detected = subjects.compactMap { $0.prefixMatch(of: header).map { String($0.1) } }
        guard detected.count >= 3, detected.count * 4 >= subjects.count * 3 else { return nil }
        // Well-known types imply Conventional Commits. A repeated custom vocabulary is kept as seen.
        let observed = Set(detected)
        return .init(allowedTypes: observed.isSubset(of: Set(types)) ? types : observed.sorted(),
                     headerLimit: nil, forbidSubjectPeriod: false)
    }

    private static func readConfig(at root: URL) -> Self? {
        for name in configNames {
            if let data = configData(root.appendingPathComponent(name)) {
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                if let json { return rules(in: json) }
                if let source = String(data: data, encoding: .utf8), let convention = rules(inText: source) { return convention }
            }
        }
        if let data = configData(root.appendingPathComponent("package.json")),
           let package = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let config = package["commitlint"] as? [String: Any] {
            return rules(in: config)
        }
        return nil
    }

    private static func configData(_ url: URL) -> Data? {
        let limit = 128 * 1024
        guard let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size <= limit,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    private static func rules(in value: [String: Any]) -> Self {
        let conventional = (value["extends"] as? [String])?.contains("@commitlint/config-conventional") == true
            || (value["extends"] as? String) == "@commitlint/config-conventional"
        var result = Self(headerLimit: conventional ? 100 : nil, forbidSubjectPeriod: conventional)
        let rules = value["rules"] as? [String: [Any]] ?? [:]
        if let rule = rules["type-enum"], rule.count == 3, (rule[0] as? Int ?? 0) > 0,
           rule[1] as? String == "always", let types = rule[2] as? [String] { result.useTypes(types) }
        if let rule = rules["header-max-length"], let severity = rule.first as? Int {
            if severity == 0 { result.headerLimit = nil }
            else if rule.count == 3, rule[1] as? String == "always", let limit = rule[2] as? Int, (1...2_000).contains(limit) {
                result.headerLimit = limit
            }
        }
        if let rule = rules["subject-full-stop"], let severity = rule.first as? Int {
            if severity == 0 { result.forbidSubjectPeriod = false }
            else if rule.count == 3 {
                result.forbidSubjectPeriod = rule[1] as? String == "never" && rule[2] as? String == "."
            }
        }
        return result
    }

    private static func rules(inText source: String) -> Self? {
        // Config code is never run. Recognize literal presets and inline settings in JS/TS or YAML.
        let conventional = source.contains("@commitlint/config-conventional")
        let types = source.firstMatch(of: #/['"]?type-enum['"]?\s*:\s*\[\s*[12]\s*,\s*['"]?always['"]?\s*,\s*\[([^\]]*)\]\s*,?\s*\]/#)
        let maxLength = source.firstMatch(of: #/['"]?header-max-length['"]?\s*:\s*\[\s*([012])\s*(?:,\s*['"]?always['"]?\s*,\s*(\d+))?\s*,?\s*\]/#)
        let period = source.firstMatch(of: #/['"]?subject-full-stop['"]?\s*:\s*\[\s*([012])\s*(?:,\s*['"]?never['"]?\s*,\s*['"]\.['"])?\s*,?\s*\]/#)
        guard conventional || types != nil || maxLength != nil || period != nil else { return nil }
        var result = Self(headerLimit: conventional ? 100 : nil, forbidSubjectPeriod: conventional)
        if let types {
            result.useTypes(types.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\""))) })
        }
        if let maxLength {
            if maxLength.1 == "0" { result.headerLimit = nil }
            else if let value = maxLength.2.flatMap({ Int($0) }), (1...2_000).contains(value) { result.headerLimit = value }
        }
        if let period { result.forbidSubjectPeriod = period.1 != "0" }
        return result
    }

    private mutating func useTypes(_ types: [String]) {
        let valid = types.filter { $0.wholeMatch(of: Self.typePattern) != nil }
        if !valid.isEmpty { allowedTypes = valid }
    }
}

struct AICommitMessageFormat {
    private struct Fields: Decodable {
        let type: String?
        let subject: String
        let body: String?
        let scope: String?
        let breaking: Bool?
    }

    let language: AICommitMessagePreferences.Language
    let template: AICommitTemplate?
    let convention: AICommitConvention?

    var instructions: String {
        var rules: [String] = []
        switch language {
        case .automatic: break
        case .chinese: rules.append("Write the subject and body in Simplified Chinese, except code identifiers and proper names. Keep structural tokens such as commit types in English.")
        case .english: rules.append("Write the subject and body in English.")
        }
        if template != nil || convention != nil {
            rules.append(#"Return a single JSON object only, using {"type":"fix","subject":"short subject","body":"","scope":"","breaking":false}. Use a single line for subject and no type prefix in subject. Use an empty body unless details are useful."#)
            if template?.usesType == true { rules.append("Use a single short category such as fix, feat, docs, or chore for type.") }
            if let convention {
                rules.append("Use exactly one of these commit types: " + convention.allowedTypes.joined(separator: ", ") + ". Add a scope only if it is apparent and mark breaking only if the input clearly shows it.")
                if let limit = convention.headerLimit { rules.append("The full header, including type and optional scope, must be at most \(limit) characters.") }
                if convention.forbidSubjectPeriod { rules.append("Do not end the subject with a period.") }
            }
        } else {
            rules.append("Return only the commit message.")
        }
        return rules.joined(separator: " ")
    }

    func draft(from response: String) -> String? {
        let output = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty, !output.contains("\0"), output.utf8.count <= 16_000 else { return nil }
        guard template != nil || convention != nil else { return output }
        guard let fields = try? JSONDecoder().decode(Fields.self, from: Data(output.utf8)) else { return nil }
        let subject = fields.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (fields.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let type = fields.type ?? ""
        guard !subject.isEmpty, subject.rangeOfCharacter(from: .newlines) == nil,
              !subject.contains("\0"), !body.contains("\0") else { return nil }
        let message: String
        if let template {
            guard !template.usesType || type.wholeMatch(of: AICommitConvention.typePattern) != nil else { return nil }
            message = template.render(type: type, subject: subject, body: body)
        } else if let convention {
            guard convention.allowedTypes.contains(type),
                  !convention.forbidSubjectPeriod || !subject.hasSuffix(".") else { return nil }
            let scope = fields.scope?.trimmingCharacters(in: .whitespaces) ?? ""
            guard scope.rangeOfCharacter(from: .newlines) == nil, !scope.contains("("), !scope.contains(")"), !scope.contains("\0") else { return nil }
            let header = type + (scope.isEmpty ? "" : "(\(scope))") + (fields.breaking == true ? "!" : "") + ": " + subject
            if let limit = convention.headerLimit, header.utf16.count > limit { return nil }
            message = body.isEmpty ? header : header + "\n\n" + body
        } else { return nil }
        return message.utf8.count <= 16_000 ? message : nil
    }
}
