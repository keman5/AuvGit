import SwiftUI
import Foundation
import Security
import GitCore
import AuvGitLocalization

struct AICommitAPIError: LocalizedError {
    let statusCode: Int
    let message: String
    var errorDescription: String? { "API request failed (\(statusCode)): \(message)" }
    var displayMessage: String {
        L10n.text("API request failed (%@): %@", table: "AICommit",
                  arguments: [String(statusCode), GitCommandLog.redact(message)])
    }
}

enum AICommitAPI {
    static func endpointURL(from value: String) throws -> URL {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let host = components.host,
              components.scheme == "https" || (components.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)) else {
            throw AICommitFailure("Invalid API endpoint")
        }
        let path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        if !path.hasSuffix("/chat/completions") {
            components.path = path + "/chat/completions"
        }
        guard let url = components.url else { throw AICommitFailure("Invalid API endpoint") }
        return url
    }

    static func message(from data: Data, response: HTTPURLResponse) throws -> String {
        guard data.count <= 256_000 else { throw AICommitFailure("AI returned an invalid commit message") }
        guard (200..<300).contains(response.statusCode) else {
            struct ErrorResponse: Decodable { struct APIError: Decodable { let message: String }; let error: APIError }
            let detail = (try? JSONDecoder().decode(ErrorResponse.self, from: data).error.message)
                ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            throw AICommitAPIError(statusCode: response.statusCode, message: detail)
        }
        struct Response: Decodable { struct Choice: Decodable { struct Message: Decodable { let content: String }; let message: Message }; let choices: [Choice] }
        guard let value = try? JSONDecoder().decode(Response.self, from: data).choices.first?.message.content else {
            let type = response.value(forHTTPHeaderField: "Content-Type") ?? aiCommitText("Unknown content type")
            throw AICommitAPIError(statusCode: response.statusCode, message: L10n.text("Invalid response (%@)", table: "AICommit", arguments: [type]))
        }
        return value
    }
}

enum AICommitService {
    static func generate(prompt: String, configuration: AICommitConfiguration) async throws -> String {
        let value: String
        if configuration.provider == "codex" {
            value = try await AICommitCLI.generate(prompt: prompt, configuration: configuration)
        } else if configuration.provider == "api" {
            let endpoint = try AICommitAPI.endpointURL(from: configuration.endpoint)
            let key = try AICommitSecret.read(); guard !key.isEmpty else { throw AICommitFailure("API key is required") }
            var request = URLRequest(url: endpoint, timeoutInterval: 90)
            request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": configuration.model, "messages": [["role": "user", "content": prompt]]])
            let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw AICommitFailure("Generation failed; check AI settings") }
            value = try AICommitAPI.message(from: data, response: response)
        } else { throw AICommitFailure("Choose an AI service first") }
        let message = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, message.utf8.count <= 16_000 else { throw AICommitFailure("AI returned an invalid commit message") }
        return message
    }
}

/// Runs in a disposable empty directory, never in the repository. Patch goes through stdin.
enum AICommitCLI {
    /// Carry only the selected provider's transport settings. The original user
    /// config, MCP servers, hooks, plugins and project instructions never load.
    static func isolatedProviderConfig(from home: URL) -> String? {
        guard let source = try? String(contentsOf: home.appendingPathComponent("config.toml"), encoding: .utf8) else { return nil }
        let lines = source.components(separatedBy: .newlines)
        let pattern = try! NSRegularExpression(pattern: #"^\s*model_provider\s*=\s*["']([A-Za-z0-9_-]+)["']\s*(?:#.*)?$"#)
        var provider: String?
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("[") { break }
            let string = line as NSString
            if let match = pattern.firstMatch(in: line, range: NSRange(location: 0, length: string.length)) { provider = string.substring(with: match.range(at: 1)) }
        }
        guard let provider else { return nil }
        let allowed: Set<String> = ["name", "base_url", "wire_api", "env_key", "experimental_bearer_token", "requires_openai_auth", "supports_websockets", "request_max_retries", "stream_max_retries", "stream_idle_timeout_ms"]
        var selected = false, values: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { selected = line == "[model_providers." + provider + "]"; continue }
            guard selected, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard allowed.contains(key), !value.hasPrefix("\"\"\""), !value.hasPrefix("'" + "''") else { continue }
            values.append(key + " = " + value)
        }
        guard !values.isEmpty else { return nil }
        return "model_provider = \"" + provider + "\"\n[model_providers." + provider + "]\n" + values.joined(separator: "\n") + "\n"
    }
    static func generate(prompt: String, configuration: AICommitConfiguration) async throws -> String {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("AuvGit-AI-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let executable = AICommitConfiguration.resolvedExecutable(configuration.executable)
        guard FileManager.default.isExecutableFile(atPath: executable) else { throw AICommitFailure("Codex executable was not found") }
        let isolatedHome = temporary.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let authHome = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        if let providerConfig = isolatedProviderConfig(from: authHome) {
            let config = isolatedHome.appendingPathComponent("config.toml")
            try Data(providerConfig.utf8).write(to: config, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        }
        let auth = authHome.appendingPathComponent("auth.json")
        if FileManager.default.fileExists(atPath: auth.path) {
            try FileManager.default.copyItem(at: auth, to: isolatedHome.appendingPathComponent("auth.json"))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: isolatedHome.appendingPathComponent("auth.json").path)
        }
        let output = temporary.appendingPathComponent("message.txt"), input = temporary.appendingPathComponent("prompt.txt")
        try Data(prompt.utf8).write(to: input, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = isolatedHome.path
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (environment["PATH"] ?? "")
        let arguments = ["exec", "--ephemeral", "--skip-git-repo-check", "--sandbox", "read-only", "--color", "never", "--model", configuration.model, "--enable", "skip_host_skill_discovery", "--disable", "skill_search", "--disable", "apps", "--disable", "shell_tool", "--disable", "unified_exec", "--config", "web_search=\"disabled\"", "--config", "developer_instructions=\"Return only the requested commit message or structured fields. Do not call any tools or access files.\"", "--output-last-message", output.path, "-"]
        let status: Int32
        do { status = try await BoundedProcess().run(executable: URL(fileURLWithPath: executable), arguments: arguments, directory: temporary, environment: environment, input: input) }
        catch BoundedProcessError.timedOut { throw AICommitFailure("Generation timed out") }
        guard status == 0 else { throw AICommitFailure("Codex generation failed; check login, executable and model") }
        guard let size = try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber, size.intValue <= 16_000 else { throw AICommitFailure("Generation failed; check AI settings") }
        return try String(contentsOf: output, encoding: .utf8)
    }
}
