import Foundation
import Darwin

public struct CodexModelChoice: Sendable {
    public let id: String
    public let reasoningOptions: [String]
    public let defaultReasoning: String?
}

/// Executes a fresh Codex CLI session for each benchmark attempt.
///
/// Codex is an agent runtime, rather than the Responses API. The execution
/// profile deliberately records the isolation switches used here so callers do
/// not compare this series as though the requests had identical system context.
public final class CodexProvider: ModelProvider, @unchecked Sendable {
    public let executableURL: URL
    private let timeout: TimeInterval
    private let versionLock = NSLock()
    private var cachedCLIVersion: String?

    public init(executableURL: URL, timeout: TimeInterval = 600) {
        self.executableURL = executableURL
        self.timeout = timeout
    }

    /// Reads the catalog of the same CLI used for generation.
    public func listedGPTModels() async throws -> [String] {
        try await modelChoices().map(\.id)
    }

    public func modelChoices() async throws -> [CodexModelChoice] {
        struct Catalog: Decodable {
            struct Entry: Decodable {
                let slug: String
                let visibility: String
                struct Level: Decodable { let effort: String }
                let supported_reasoning_levels: [Level]?
                let default_reasoning_level: String?
            }
            let models: [Entry]
        }
        let output = try await run(executableURL: executableURL, arguments: ["debug", "models"], timeout: min(timeout, 12))
        guard output.status == 0 else {
            throw ProviderFailure(type: "codex_model_catalog", message: "Could not load the Codex model list.")
        }
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(output.standardOutput.utf8))
        var seen = Set<String>()
        return catalog.models.compactMap { entry in
            guard entry.visibility == "list", entry.slug.hasPrefix("gpt-"), seen.insert(entry.slug).inserted else { return nil }
            let supported = entry.supported_reasoning_levels?.map(\.effort) ?? []
            let options = ProviderID.codex.descriptor.reasoningOptions.filter(supported.contains)
            return CodexModelChoice(id: entry.slug, reasoningOptions: options, defaultReasoning: entry.default_reasoning_level)
        }
    }

    public func executionProfile(for request: GenerationRequest) async -> String? {
        if let cached = versionLock.withLock({ cachedCLIVersion }) { return executionProfile(for: request, cliVersion: cached) }
        let fallbackProfile = executionProfile(for: request, cliVersion: "unknown")
        guard !Task.isCancelled,
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            return fallbackProfile
        }

        do {
            let output = try await run(executableURL: executableURL, arguments: ["--version"], timeout: min(timeout, 2))
            guard output.status == 0 else {
                versionLock.withLock { cachedCLIVersion = "unknown" }
                return fallbackProfile
            }
            let version = output.standardOutput
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> String? in
                    let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
                .first
            let value = version ?? "unknown"
            versionLock.withLock { cachedCLIVersion = value }
            return executionProfile(for: request, cliVersion: value)
        } catch {
            versionLock.withLock { cachedCLIVersion = "unknown" }
            return fallbackProfile
        }
    }

    public func generate(_ request: GenerationRequest) async throws -> ProviderResponse {
        guard !Task.isCancelled else {
            throw ProviderFailure(type: "cancelled", message: "Codex generation was cancelled.", status: .cancelled)
        }

        let profile = await executionProfile(for: request) ?? executionProfile(for: request, cliVersion: "unknown")
        guard !Task.isCancelled else {
            throw ProviderFailure(type: "cancelled", message: "Codex generation was cancelled.", status: .cancelled, executionProfile: profile)
        }
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw ProviderFailure(type: "codex_not_found", message: "The Codex CLI executable was not found.", executionProfile: profile)
        }

        let sandboxDirectory: URL
        do {
            sandboxDirectory = try makeSandboxDirectory()
        } catch {
            throw ProviderFailure(type: "codex_sandbox_failed", message: "Could not create the Codex isolation directory.", executionProfile: profile)
        }
        defer { try? FileManager.default.removeItem(at: sandboxDirectory) }

        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Waiting for a single Codex SVG response")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let arguments = codexArguments(for: request, sandboxDirectory: sandboxDirectory)
        let output: ProcessOutput
        do {
            output = try await run(executableURL: executableURL, arguments: arguments, timeout: timeout, logURL: request.codexEventLogURL)
        } catch let failure as ProviderFailure {
            throw ProviderFailure(
                type: failure.type,
                message: failure.message,
                rawResponse: failure.rawResponse,
                status: failure.status,
                returnedModel: failure.returnedModel,
                usage: failure.usage,
                executionProfile: profile
            )
        } catch is CancellationError {
            throw ProviderFailure(type: "cancelled", message: "Codex generation was cancelled.", status: .cancelled, executionProfile: profile)
        } catch {
            throw ProviderFailure(type: "codex_launch_failed", message: "Could not launch the Codex CLI.", executionProfile: profile)
        }

        guard output.status == 0 else {
            throw ProviderFailure(
                type: "codex_exit_\(output.status)",
                message: "Codex CLI did not complete this generation (exit code \(output.status)).",
                rawResponse: output.standardOutput.isEmpty ? nil : output.standardOutput,
                executionProfile: profile
            )
        }

        let parsed: ParsedCodexResponse
        do {
            parsed = try Self.parseJSONL(output.standardOutput)
        } catch let failure as ProviderFailure {
            throw ProviderFailure(type: failure.type, message: failure.message, rawResponse: output.standardOutput, status: failure.status, executionProfile: profile)
        } catch {
            throw ProviderFailure(type: "codex_jsonl_invalid", message: "The Codex CLI event stream could not be validated.", rawResponse: output.standardOutput, executionProfile: profile)
        }

        return ProviderResponse(
            rawResponse: output.standardOutput,
            content: parsed.content,
            returnedModel: nil,
            usage: parsed.usage,
            executionProfile: profile
        )
    }

    /// Internal so the event boundary can be tested without invoking a model.
    /// Only the event sequence observed in the live canary is accepted.
    static func parseJSONL(_ raw: String) throws -> ParsedCodexResponse {
        let lines = raw.split(whereSeparator: \.isNewline)
        guard !lines.isEmpty else {
            throw ProviderFailure(type: "codex_jsonl_empty", message: "The Codex CLI did not return events.")
        }

        var expected = 0
        var sawHostNotice = false
        var messageTexts: [String] = []
        var usage: TokenUsage?
        let decoder = JSONDecoder()

        for line in lines {
            let event: CodexEvent
            do {
                event = try decoder.decode(CodexEvent.self, from: Data(line.utf8))
            } catch {
                throw ProviderFailure(type: "codex_jsonl_invalid", message: "The Codex CLI returned a non-JSON event.")
            }

            switch (expected, event.type) {
            case (0, "thread.started"):
                guard event.item == nil, event.usage == nil else {
                    throw ProviderFailure(type: "codex_event_rejected", message: "The Codex CLI start event violates the one-turn contract.")
                }
                expected = 1
            case (1, "item.completed") where !sawHostNotice && event.item?.isHostDisabledNotice == true && event.usage == nil:
                // CLI 0.180 reports our disabled JS host as a startup warning.
                sawHostNotice = true
            case (1, "turn.started"):
                guard event.item == nil, event.usage == nil else {
                    throw ProviderFailure(type: "codex_event_rejected", message: "The Codex CLI turn event violates the one-turn contract.")
                }
                expected = 2
            case (2, "item.completed"):
                guard let item = event.item, item.type == "agent_message",
                      let text = item.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      event.usage == nil else {
                    throw ProviderFailure(type: "codex_activity_rejected", message: "The Codex CLI used a tool, failed, or emitted unknown activity in the first turn.")
                }
                messageTexts.append(text)
            case (2, "turn.completed"):
                guard !messageTexts.isEmpty, event.item == nil, let reportedUsage = event.usage else {
                    throw ProviderFailure(type: "codex_event_rejected", message: "The Codex CLI did not provide a verifiable completion event.")
                }
                usage = reportedUsage.tokenUsage
                expected = 3
            default:
                throw ProviderFailure(type: "codex_activity_rejected", message: "The Codex CLI used a tool, emitted multiple turns, or produced unknown activity.")
            }
        }

        guard expected == 3, !messageTexts.isEmpty, let usage else {
            throw ProviderFailure(type: "codex_event_rejected", message: "The Codex CLI did not complete the single first response.")
        }
        return ParsedCodexResponse(content: messageTexts.joined(separator: "\n"), usage: usage)
    }

    private func modernToolFlags(_ version: String) -> [String] {
        guard version.hasPrefix("codex-cli "), let number = version.split(separator: " ").dropFirst().first else { return [] }
        let parts = number.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return [] }
        if major > 0 || minor >= 180 { return ["--disable", "code_mode_host", "--no-subagents"] }
        if minor >= 166 { return ["--disable", "code_mode_host"] }
        return []
    }

    private func executionProfile(for request: GenerationRequest, cliVersion: String) -> String {
        "codex-cli;fresh-session;ephemeral;isolated-best-effort;user-config=ignored;execpolicy-rules=ignored;hooks=disabled;plugins=disabled;apps=disabled;memories=disabled;multi-agent=disabled;shell-tool=disabled;unified-exec=disabled;browser-use=disabled;computer-use=disabled;image-generation=disabled;host-skill-discovery=skipped;project-doc-max-bytes=0;sandbox=read-only;reasoning=\(request.reasoning);jsonl=whitelist;tool-policy=direct-svg-v1;code-mode-host=\(modernToolFlags(cliVersion).isEmpty ? "legacy" : "disabled");timeout=\(Int(timeout));output-limit=unavailable;cli-version=\(cliVersion)"
    }

    private func codexArguments(for request: GenerationRequest, sandboxDirectory: URL) -> [String] {
        let flags = modernToolFlags(versionLock.withLock { cachedCLIVersion ?? "unknown" })
        return ["exec", "--strict-config", "--ignore-user-config", "--ignore-rules"] + flags + [
            "--disable", "hooks", "--disable", "plugins", "--disable", "apps",
            "--disable", "memories", "--disable", "multi_agent", "--disable", "shell_tool",
            "--disable", "unified_exec", "--disable", "browser_use", "--disable", "computer_use",
            "--disable", "image_generation", "--enable", "skip_host_skill_discovery",
            "-c", "developer_instructions=\"This is a single-response drawing benchmark. Do not call any tool, including functions.exec, or use files or code execution. Respond directly with only the complete SVG markup.\"",
            "-c", "project_doc_max_bytes=0", "-c", "suppress_unstable_features_warning=true",
            "-c", "model_reasoning_effort=\(tomlQuoted(request.reasoning))",
            "--model", request.model, "--sandbox", "read-only", "--ephemeral",
            "--skip-git-repo-check", "--json", "--color", "never", "--cd", sandboxDirectory.path,
            request.prompt
        ]
    }

    private func tomlQuoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func makeSandboxDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PelicanSentinel-Codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func run(executableURL: URL, arguments: [String], timeout: TimeInterval, logURL: URL? = nil) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = ProcessInfo.processInfo.environment
        let preferredPath = [
            executableURL.deletingLastPathComponent().path,
            NSHomeDirectory() + "/.local/bin",
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ].joined(separator: ":")
        environment["PATH"] = [preferredPath, environment["PATH"]].compactMap { $0 }.joined(separator: ":")
        process.environment = environment
        let pipe = Pipe()
        // Read the available bytes ourselves. A descendant holding the write end must
        // never keep us waiting for EOF after the CLI has exited.
        let input = pipe.fileHandleForReading
        let fd = input.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            throw ProviderFailure(type: "codex_launch_failed", message: "Could not prepare the Codex CLI output pipe.")
        }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe.fileHandleForWriting
        process.standardError = FileHandle.nullDevice // CLI diagnostics may include credentials.
        let generating = arguments.first == "exec"
        var capture = CodexCapture(isGeneration: generating, logURL: logURL)
        try Task.checkCancellation()
        do { try process.run() } catch {
            throw ProviderFailure(type: "codex_launch_failed", message: "Could not launch the Codex CLI.")
        }
        try? pipe.fileHandleForWriting.close()
        let start = ContinuousClock.now
        let awakeStart = SuspendingClock.now
        let deadline = start.advanced(by: .seconds(max(timeout, 0.1)))
        var stoppedAfterCompletion = false
        do {
            while true {
                try Task.checkCancellation()
                let exited = !process.isRunning
                try capture.drain(fd, final: exited)
                if exited { break }
                let now = ContinuousClock.now
                if capture.sawTool || capture.finishedAt.map({ now >= $0.advanced(by: .seconds(1)) }) == true || now >= deadline {
                    stoppedAfterCompletion = capture.finishedAt != nil && !capture.sawTool
                    await Self.stop(process)
                    try capture.drain(fd, final: true)
                    try Task.checkCancellation()
                    if capture.sawTool || stoppedAfterCompletion { break }
                    let slept = start.duration(to: now) - awakeStart.duration(to: .now) > .seconds(1)
                    let detail = capture.text.isEmpty ? "No events received." : "Partial events retained."
                    throw ProviderFailure(type: slept ? "codex_timeout_sleep" : "codex_timeout",
                        message: "Codex CLI timed out. " + (slept ? "System sleep was detected. " : "") + detail,
                        rawResponse: capture.nonemptyText)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            await Self.stop(process)
            if error is CancellationError {
                try? capture.drain(fd, final: true)
                throw ProviderFailure(type: "cancelled", message: "Codex generation was cancelled.",
                                      rawResponse: capture.nonemptyText, status: .cancelled)
            }
            throw error
        }
        if capture.sawTool {
            throw ProviderFailure(type: "codex_activity_rejected", message: "The Codex CLI attempted to use a tool.",
                                  rawResponse: capture.nonemptyText)
        }
        // A successful turn is still subject to the full one-turn parser, including
        // any extra activity seen while the CLI was shutting down.
        return ProcessOutput(status: stoppedAfterCompletion ? 0 : process.terminationStatus,
                             standardOutput: capture.text)
    }

    private static func stop(_ process: Process) async {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        await Task.detached {
            for _ in 0..<20 {
                if !process.isRunning { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning, pid > 0 { _ = Darwin.kill(pid, SIGKILL) }
            process.waitUntilExit()
        }.value
    }
}

/// Executes one explicit OpenAI Responses API request without prior context or tools.
public final class OpenAIProvider: ModelProvider, @unchecked Sendable {
    private let apiKey: String
    private let session: URLSession
    private let endpoint: URL

    public init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
        self.endpoint = URL(string: "https://api.openai.com/v1/responses")!
    }

    public func executionProfile(for request: GenerationRequest) async -> String? {
        responseExecutionProfile(for: request)
    }

    public func generate(_ request: GenerationRequest) async throws -> ProviderResponse {
        let profile = responseExecutionProfile(for: request)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw ProviderFailure(type: "missing_api_key", message: "OpenAI API key is not configured.", executionProfile: profile)
        }

        let body: Data
        do {
            body = try JSONEncoder().encode(ResponsesRequest(
                model: request.model,
                input: request.prompt,
                reasoning: request.reasoning == "default" ? nil : .init(effort: request.reasoning),
                maxOutputTokens: request.outputLimit,
                store: false
            ))
        } catch {
            throw ProviderFailure(type: "request_encoding_failed", message: "Could not construct the OpenAI request.", executionProfile: profile)
        }

        let result: ProviderHTTPResponse
        do {
            result = try await ProviderHTTP.postJSON(
                to: endpoint,
                headers: ["Authorization": "Bearer \(key)"],
                body: body,
                session: session)
        } catch {
            throw ProviderHTTP.transportFailure(error, provider: "OpenAI API", profile: profile)
        }

        let rawResponse = String(decoding: result.data, as: UTF8.self)
        let responseMetadata = try? JSONDecoder().decode(ResponsesResponse.self, from: result.data)
        guard (200...299).contains(result.response.statusCode) else {
            throw ProviderHTTP.httpFailure(
                provider: "OpenAI API",
                statusCode: result.response.statusCode,
                rawResponse: rawResponse,
                apiKey: key,
                profile: profile,
                returnedModel: responseMetadata?.model,
                usage: responseMetadata?.usage?.tokenUsage ?? .init())
        }

        let decoded: ResponsesResponse
        do {
            decoded = try JSONDecoder().decode(ResponsesResponse.self, from: result.data)
        } catch {
            throw ProviderFailure(type: "response_decode_failed", message: "OpenAI returned an unreadable response.", rawResponse: ProviderHTTP.redacted(rawResponse, apiKey: key), executionProfile: profile)
        }

        guard decoded.status == "completed", decoded.error == nil, decoded.incompleteDetails == nil else {
            let limited = decoded.incompleteDetails?.reason == "max_output_tokens"
            throw ProviderFailure(
                type: limited ? "output_truncated" : "response_not_completed",
                message: limited ? "OpenAI stopped at the output limit." : "OpenAI did not complete the response.",
                rawResponse: ProviderHTTP.redacted(rawResponse, apiKey: key),
                status: limited ? .outputTruncated : .apiError,
                returnedModel: decoded.model,
                usage: decoded.usage?.tokenUsage ?? .init(),
                executionProfile: profile
            )
        }

        let messages = (decoded.output ?? []).filter {
            $0.type == "message" && $0.role == "assistant"
        }
        let parts: [ResponsesResponse.Content] = messages.flatMap { $0.content ?? [] }
        let texts: [String] = parts.compactMap { $0.type == "output_text" ? $0.text : nil }
        let content = texts.joined()
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderFailure(
                type: "empty_response",
                message: "OpenAI did not return text.",
                rawResponse: ProviderHTTP.redacted(rawResponse, apiKey: key),
                status: .emptyResponse,
                returnedModel: decoded.model,
                usage: decoded.usage?.tokenUsage ?? .init(),
                executionProfile: profile
            )
        }

        return ProviderResponse(
            rawResponse: ProviderHTTP.successfulRaw(rawResponse, apiKey: key),
            content: content,
            returnedModel: decoded.model,
            usage: decoded.usage?.tokenUsage ?? .init(),
            executionProfile: profile
        )
    }

    private func responseExecutionProfile(for request: GenerationRequest) -> String {
        "openai-responses-v1;no-context;no-tools;store=false;reasoning=\(request.reasoning);max-output-tokens=\(request.outputLimit)"
    }

}

struct ParsedCodexResponse: Sendable {
    let content: String
    let usage: TokenUsage
}

private struct ProcessOutput: Sendable {
    let status: Int32
    let standardOutput: String
}

/// A single reader owns byte ordering, including split UTF-8 and trailing events.
/// Keep a private, readable checkpoint of complete lines during generation.
private struct CodexCapture {
    let isGeneration: Bool
    let logURL: URL?
    var finishedAt: ContinuousClock.Instant?
    var sawTool = false
    var text = ""
    var nonemptyText: String? { text.isEmpty ? nil : text }
    var pending = Data()
    var received = 0

    mutating func drain(_ fd: Int32, final: Bool) throws {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n == -1 && errno == EINTR { continue }
            if n == 0 || (n == -1 && errno == EAGAIN) { break }
            guard n > 0 else {
                throw ProviderFailure(type: "codex_read_failed", message: "Could not read the CLI output.", rawResponse: nonemptyText)
            }
            received += n
            guard received <= 16 * 1024 * 1024 else {
                throw ProviderFailure(type: "codex_output_limit", message: "CLI output exceeded 16 MiB.", rawResponse: nonemptyText, status: .outputTruncated)
            }
            pending.append(contentsOf: buffer.prefix(n))
        }
        guard isGeneration else {
            if final { text = String(decoding: pending, as: UTF8.self) }
            return
        }
        var batch = Data()
        while !pending.isEmpty {
            let newline = pending.firstIndex(of: 10)
            guard let end = newline ?? (final ? pending.endIndex : nil) else { break }
            let line = pending[..<end]
            defer { pending.removeSubrange(..<(newline.map { $0 + 1 } ?? end)) }
            guard !line.isEmpty else { continue }
            if let event = try? JSONDecoder().decode(CodexEvent.self, from: line) {
                if event.type == "turn.completed" { finishedAt = finishedAt ?? .now }
                if let kind = event.item?.type, ["tool_call", "command_execution", "mcp_tool_call", "web_search", "file_change"].contains(kind) {
                    sawTool = true
                }
                if event.item?.type == "error", event.item?.isHostDisabledNotice != true {
                    batch.append(contentsOf: #"{"type":"item.completed","item":{"type":"error","message":"redacted"}}"#.utf8)
                } else if event.type == "error" || event.type == "turn.failed" {
                    let reason = String(decoding: line, as: UTF8.self).localizedCaseInsensitiveContains("reconnecting") ? "reconnecting" : "redacted"
                    batch.append(contentsOf: "{\"type\":\"\(event.type)\",\"message\":\"\(reason)\"}".utf8)
                } else {
                    batch.append(line)
                }
            } else {
                // Never persist arbitrary stderr-like text masquerading as an event.
                batch.append(contentsOf: "[invalid CLI event redacted]".utf8)
            }
            batch.append(10)
        }
        guard !batch.isEmpty else { return }
        text += String(decoding: batch, as: UTF8.self)
        if let logURL {
            do {
                let log = try FileHandle(forWritingTo: logURL)
                defer { try? log.close() }
                try log.seekToEnd()
                try log.write(contentsOf: batch)
            } catch {
                throw ProviderFailure(type: "storage_error", message: "Could not save CLI events.", rawResponse: text, status: .storageError)
            }
        }
    }
}

private struct CodexEvent: Decodable {
    let type: String
    let item: CodexItem?
    let usage: CodexUsage?
}

private struct CodexItem: Decodable {
    let type: String
    let text: String?
    let severity: String?
    let message: String?
    var isHostDisabledNotice: Bool {
        type == "error" && severity == "warning" && text == nil &&
        message == "Code Mode is unavailable because code-mode host is disabled. Code mode will fail closed; enable `features.code_mode_host` and install `codex-code-mode-host`."
    }
}

private struct CodexUsage: Decodable {
    let inputTokens: Int?
    let outputTokens: Int?
    let reasoningOutputTokens: Int?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case reasoningOutputTokens = "reasoning_output_tokens"
    }

    var tokenUsage: TokenUsage {
        let countedTokens = [inputTokens, outputTokens].compactMap { $0 }
        return TokenUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            reasoningTokens: reasoningOutputTokens,
            totalTokens: countedTokens.isEmpty ? nil : countedTokens.reduce(0, +)
        )
    }
}

private struct ResponsesRequest: Encodable {
    struct Reasoning: Encodable { let effort: String }
    let model: String
    let input: String
    let reasoning: Reasoning?
    let maxOutputTokens: Int
    let store: Bool

    enum CodingKeys: String, CodingKey {
        case model, input, reasoning, store
        case maxOutputTokens = "max_output_tokens"
    }
}

private struct ResponsesResponse: Decodable {
    struct Output: Decodable {
        let type: String?
        let role: String?
        let content: [Content]?
    }
    struct Content: Decodable {
        let type: String?
        let text: String?
    }
    struct Usage: Decodable {
        struct OutputDetails: Decodable {
            let reasoningTokens: Int?
            enum CodingKeys: String, CodingKey { case reasoningTokens = "reasoning_tokens" }
        }
        let inputTokens: Int?
        let outputTokens: Int?
        let totalTokens: Int?
        let outputDetails: OutputDetails?

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case totalTokens = "total_tokens"
            case outputDetails = "output_tokens_details"
        }

        var tokenUsage: TokenUsage {
            TokenUsage(inputTokens: inputTokens, outputTokens: outputTokens, reasoningTokens: outputDetails?.reasoningTokens, totalTokens: totalTokens)
        }
    }
    struct ErrorDetails: Decodable { let code: String? }
    struct IncompleteDetails: Decodable { let reason: String? }

    let model: String?
    let status: String?
    let output: [Output]?
    let usage: Usage?
    let error: ErrorDetails?
    let incompleteDetails: IncompleteDetails?

    enum CodingKeys: String, CodingKey {
        case model, status, output, usage, error
        case incompleteDetails = "incomplete_details"
    }
}
