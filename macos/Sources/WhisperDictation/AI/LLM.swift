import AppKit
import FoundationModels

nonisolated struct ChatMessage: Sendable, Hashable {
    enum Role: String, Sendable { case system, user, assistant }
    let role: Role
    let content: String

    static func system(_ s: String) -> ChatMessage { .init(role: .system, content: s) }
    static func user(_ s: String) -> ChatMessage { .init(role: .user, content: s) }
    static func assistant(_ s: String) -> ChatMessage { .init(role: .assistant, content: s) }
}

enum LLMError: LocalizedError {
    case claudeMissing
    case claudeLogin
    case claudeFailed(String)
    case appleUnavailable(String)
    case ollama(String)
    case noJSON

    var errorDescription: String? {
        switch self {
        case .claudeMissing:
            "Claude-CLI nicht gefunden. Installieren und einmal „claude“ im Terminal starten, um dich mit deinem Abo anzumelden."
        case .claudeLogin:
            "Claude-Anmeldung abgelaufen. Starte einmal „claude“ im Terminal und melde dich mit /login neu an – danach klappt es wieder."
        case .claudeFailed(let m): "Claude meldet einen Fehler: \(m)"
        case .appleUnavailable(let m): "Apple Intelligence ist nicht verfügbar: \(m)"
        case .ollama(let m): "Ollama: \(m)"
        case .noJSON: "Keine JSON-Antwort erhalten."
        }
    }
}

/// One entry point for every AI feature (GNOME: `llm_chat`). The rest of the app never needs to
/// know which provider is behind it.
nonisolated struct LLMClient: Sendable {
    var provider: LLMProviderKind
    var claudeModel: String
    var ollamaModel: String
    var ollamaHost: String
    var keepAlive: String
    var thinking: Bool

    @MainActor static var current: LLMClient {
        let c = ConfigStore.shared.config
        return LLMClient(provider: c.llmProvider, claudeModel: c.claudeModel, ollamaModel: c.ollamaModel,
                         ollamaHost: c.ollamaHost, keepAlive: c.ollamaKeepAlive, thinking: c.ollamaThinking)
    }

    var displayName: String {
        switch provider {
        case .ollama: "Ollama · \(ollamaModel)"
        case .claude: "Claude · \(ClaudeCLI.models[claudeModel] ?? claudeModel)"
        case .apple: "Apple Intelligence"
        }
    }

    /// Chat with the selected provider. `jsonSchema` (a JSON Schema string) asks for structured
    /// output; the answer is then a JSON string. `images` are read by Claude directly; other
    /// providers get their text via on-device OCR.
    func chat(_ messages: [ChatMessage], temperature: Double = 0.3, timeout: TimeInterval = 300,
              jsonSchema: String? = nil, images: [URL] = []) async throws -> String {
        var messages = messages
        if !images.isEmpty && provider != .claude {
            let ocr = await OCR.text(from: images)
            if let last = messages.indices.last {
                messages[last] = .user(messages[last].content + "\n\n[Text aus dem Bild]\n" + ocr)
            }
        }
        switch provider {
        case .claude:
            let (system, user) = Self.flatten(messages)
            return try await ClaudeCLI.chat(model: claudeModel, system: system, user: user, timeout: timeout,
                                            jsonSchema: jsonSchema, files: images)
        case .ollama:
            let text = try await OllamaClient(host: ollamaHost).chat(
                model: ollamaModel, messages: messages, temperature: temperature, think: thinking,
                keepAlive: keepAlive, jsonSchema: jsonSchema, timeout: timeout)
            return jsonSchema != nil ? try Self.extractJSON(text) : text
        case .apple:
            let (system, user) = Self.flatten(messages)
            let text = try await AppleModel.respond(system: system, user: user, temperature: temperature,
                                                    json: jsonSchema != nil)
            return jsonSchema != nil ? try Self.extractJSON(text) : text
        }
    }

    /// Chat messages → (system, user) for single-turn providers. Few-shot pairs become tagged examples.
    static func flatten(_ messages: [ChatMessage]) -> (String, String) {
        let system = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
        let rest = messages.filter { $0.role != .system }
        if rest.count == 1 { return (system, rest[0].content) }
        var parts: [String] = []
        for m in rest.dropLast() {
            let tag = m.role == .user ? "Beispiel-Eingabe" : "Beispiel-Ausgabe"
            parts.append("<\(tag)>\n\(m.content)\n</\(tag)>")
        }
        parts.append("<Eingabe>\n\(rest.last?.content ?? "")\n</Eingabe>")
        return (system, parts.joined(separator: "\n\n"))
    }

    /// First JSON object/array in a model answer (tolerates ```json fences).
    static func extractJSON(_ text: String) throws -> String {
        guard let start = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else { throw LLMError.noJSON }
        let closer: Character = text[start] == "{" ? "}" : "]"
        guard let end = text.lastIndex(of: closer), end > start else { throw LLMError.noJSON }
        let candidate = String(text[start...end])
        guard (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) != nil else { throw LLMError.noJSON }
        return candidate
    }

    static func decode<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }
}

// MARK: - Ollama

nonisolated struct OllamaModelInfo: Identifiable, Hashable, Sendable {
    let name: String
    let size: Int64
    var id: String { name }
}

nonisolated struct OllamaClient: Sendable {
    let host: String

    static let catalog: [(name: String, quality: Int, note: String)] = [
        ("qwen2.5:7b", 5, "empfohlen (DE+EN)"),
        ("qwen2.5:14b", 5, "stärker, langsamer"),
        ("gemma3:4b", 4, "schnell, multilingual"),
        ("qwen3:4b", 4, "kompakt"),
        ("qwen2.5:3b", 3, "schnell"),
        ("llama3.2:3b", 2, "sehr schnell, schwächer"),
    ]

    private func url(_ path: String) throws -> URL {
        let base = host.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + path) else { throw LLMError.ollama("Ungültige Adresse") }
        return url
    }

    func isRunning() async -> Bool {
        guard let url = try? url("/") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    func models() async throws -> [OllamaModelInfo] {
        struct Tags: Decodable { struct M: Decodable { let name: String; let size: Int64? }; let models: [M] }
        var request = URLRequest(url: try url("/api/tags"))
        request.timeoutInterval = 4
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(Tags.self, from: data).models
            .map { OllamaModelInfo(name: $0.name, size: $0.size ?? 0) }
            .sorted { $0.name < $1.name }
    }

    /// Ollama's default context (4096 tokens) silently truncates long transcripts: size it to the prompt.
    static func contextSize(for messages: [ChatMessage]) -> Int {
        let tokens = messages.reduce(0) { $0 + $1.content.count } / 3 + 1500
        var size = 4096
        while size < tokens && size < 32_768 { size *= 2 }
        return size
    }

    func chat(model: String, messages: [ChatMessage], temperature: Double, think: Bool, keepAlive: String,
              jsonSchema: String?, timeout: TimeInterval) async throws -> String {
        var payload: [String: Any] = [
            "model": model,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
            "stream": false,
            "think": think,
            "keep_alive": keepAlive,
            "options": ["temperature": temperature, "num_ctx": Self.contextSize(for: messages)],
        ]
        if let jsonSchema, let schema = try? JSONSerialization.jsonObject(with: Data(jsonSchema.utf8)) {
            payload["format"] = schema
        }
        var request = URLRequest(url: try url("/api/chat"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw LLMError.ollama("HTTP \(status): \(String(decoding: data, as: UTF8.self).prefix(200))") }
        struct Reply: Decodable { struct M: Decodable { let content: String? }; let message: M? }
        let raw = try JSONDecoder().decode(Reply.self, from: data).message?.content ?? ""
        return raw.replacingOccurrences(of: "(?s)<think>.*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func pull(_ model: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        var request = URLRequest(url: try url("/api/pull"))
        request.httpMethod = "POST"
        request.timeoutInterval = 3600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "stream": true])
        struct Line: Decodable { let total: Int64?; let completed: Int64?; let error: String? }
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LLMError.ollama("Download fehlgeschlagen") }
        for try await line in bytes.lines {
            guard let item = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)) else { continue }
            if let error = item.error { throw LLMError.ollama(error) }
            if let total = item.total, total > 0 { progress(Double(item.completed ?? 0) / Double(total)) }
        }
    }

    func delete(_ model: String) async throws {
        var request = URLRequest(url: try url("/api/delete"))
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model])
        _ = try await URLSession.shared.data(for: request)
    }

    static var binaryPath: String? {
        ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama", "/Applications/Ollama.app/Contents/Resources/ollama"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { binaryPath != nil }

    static func startServer() {
        if FileManager.default.fileExists(atPath: "/Applications/Ollama.app") {
            NSWorkspace.shared.openApplication(at: URL(filePath: "/Applications/Ollama.app"), configuration: .init())
            return
        }
        guard let binaryPath else { return }
        let process = Process()
        process.executableURL = URL(filePath: binaryPath)
        process.arguments = ["serve"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}

// MARK: - Claude via the Claude CLI (subscription login, no API key)

/// Same approach as the GNOME version: `claude -p` headless, JSON envelope, one turn, no tools,
/// no session files. The prompt goes in on stdin, so long transcripts never hit argument limits.
nonisolated enum ClaudeCLI {
    static let models: [String: String] = [
        "haiku": "Haiku · schnell",
        "sonnet": "Sonnet · ausgewogen",
        "opus": "Opus · beste Qualität",
    ]
    static let modelOrder = ["haiku", "sonnet", "opus"]

    static var path: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude",
                          "/usr/local/bin/claude", "\(home)/.npm-global/bin/claude", "\(home)/.bun/bin/claude",
                          "\(home)/.volta/bin/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func status() async -> (Bool, String) {
        guard let path else { return (false, "Claude-CLI nicht gefunden (installieren und einmal „claude“ starten zum Anmelden)") }
        do {
            let result = try await run(path, ["--version"], stdin: nil, cwd: nil, timeout: 15)
            guard result.code == 0 else { return (false, String(result.err.prefix(160))) }
            return (true, "Claude-CLI \(result.out.trimmingCharacters(in: .whitespacesAndNewlines)) · angemeldet über dein Abo")
        } catch {
            return (false, "Claude-CLI startet nicht: \(error.localizedDescription)")
        }
    }

    /// Turns a failed CLI run into a readable error: an expired login becomes `.claudeLogin`,
    /// otherwise the message from the JSON envelope instead of the raw JSON.
    static func isLoginFailure(_ result: Output) -> Bool {
        let combined = result.out + result.err
        return ["authentication_error", "\"api_error_status\":401", "OAuth access token has expired",
                "OAuth session expired", "Failed to authenticate", "Invalid API key", "Please run /login"]
            .contains(where: combined.contains)
    }

    static func checkFailure(_ result: Output) throws {
        if isLoginFailure(result) { throw LLMError.claudeLogin }
        let envelope = try? JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any]
        if let envelope, envelope["is_error"] as? Bool == true || result.code != 0 {
            let message = (envelope["result"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (envelope["terminal_reason"] as? String) ?? "Code \(result.code)"
            throw LLMError.claudeFailed(String(message.prefix(300)))
        }
        guard result.code == 0 else {
            throw LLMError.claudeFailed("Code \(result.code): \((result.err.isEmpty ? result.out : result.err).prefix(300))")
        }
    }

    static func chat(model: String, system: String, user: String, timeout: TimeInterval,
                     jsonSchema: String?, files: [URL]) async throws -> String {
        guard let path else { throw LLMError.claudeMissing }
        var args = ["-p", "--output-format", "json", "--permission-mode", "dontAsk", "--model", model,
                    "--max-turns", files.isEmpty ? "1" : "4", "--no-session-persistence"]
        var prompt = user
        var cwd: URL?
        if !files.isEmpty {
            let folders = Array(Set(files.map { $0.deletingLastPathComponent().path })).sorted()
            cwd = URL(filePath: folders[0])
            args += ["--allowedTools", "Read"]
            for folder in folders { args += ["--add-dir", folder] }
            prompt = "Lies zuerst diese Datei(en) mit dem Read-Werkzeug: " + files.map(\.path).joined(separator: ", ") + "\n\n" + user
        }
        if !system.isEmpty { args += ["--append-system-prompt", system] }
        if let jsonSchema { args += ["--json-schema", jsonSchema] }

        var result = try await run(path, args + ["--safe-mode"], stdin: prompt, cwd: cwd, timeout: timeout)
        if result.code != 0 && result.err.contains("safe-mode") {
            result = try await run(path, args, stdin: prompt, cwd: cwd, timeout: timeout)
        }
        try checkFailure(result)
        guard let envelope = try? JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any] else {
            throw LLMError.claudeFailed("Unerwartete Antwort")
        }
        if jsonSchema != nil {
            if let structured = envelope["structured_output"], !(structured is NSNull),
               let data = try? JSONSerialization.data(withJSONObject: structured) {
                return String(decoding: data, as: UTF8.self)
            }
            return try LLMClient.extractJSON(envelope["result"] as? String ?? "")
        }
        return (envelope["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Output: Sendable { let code: Int32; let out: String; let err: String }

    static func run(_ path: String, _ args: [String], stdin: String?, cwd: URL?, timeout: TimeInterval) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(filePath: path)
                process.arguments = args
                if let cwd { process.currentDirectoryURL = cwd }
                var env = ProcessInfo.processInfo.environment
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
                process.environment = env
                let tmp = FileManager.default.temporaryDirectory
                let outURL = tmp.appending(path: "wd-claude-\(UUID().uuidString).out")
                let errURL = tmp.appending(path: "wd-claude-\(UUID().uuidString).err")
                FileManager.default.createFile(atPath: outURL.path, contents: nil)
                FileManager.default.createFile(atPath: errURL.path, contents: nil)
                defer {
                    try? FileManager.default.removeItem(at: outURL)
                    try? FileManager.default.removeItem(at: errURL)
                }
                guard let outHandle = try? FileHandle(forWritingTo: outURL),
                      let errHandle = try? FileHandle(forWritingTo: errURL) else {
                    continuation.resume(throwing: LLMError.claudeFailed("Temporäre Datei"))
                    return
                }
                process.standardOutput = outHandle
                process.standardError = errHandle
                let input = Pipe()
                process.standardInput = input
                do { try process.run() } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                if let stdin { try? input.fileHandleForWriting.write(contentsOf: Data(stdin.utf8)) }
                try? input.fileHandleForWriting.close()
                process.waitUntilExit()
                killer.cancel()
                try? outHandle.close()
                try? errHandle.close()
                let out = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
                let err = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
                continuation.resume(returning: Output(code: process.terminationStatus, out: out, err: err))
            }
        }
    }
}

// MARK: - Apple Intelligence (on-device Foundation Model)

nonisolated enum AppleModel {
    static var availability: (Bool, String) {
        switch SystemLanguageModel.default.availability {
        case .available: return (true, "Verfügbar · läuft komplett auf diesem Mac")
        case .unavailable(let reason): return (false, String(describing: reason))
        }
    }

    static func respond(system: String, user: String, temperature: Double, json: Bool) async throws -> String {
        let (ok, reason) = availability
        guard ok else { throw LLMError.appleUnavailable(reason) }
        let instructions = json ? system + "\n\nAntworte ausschließlich mit gültigem JSON." : system
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: user, options: GenerationOptions(temperature: temperature))
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
