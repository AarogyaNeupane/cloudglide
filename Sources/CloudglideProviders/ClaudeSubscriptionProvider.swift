import Foundation
@preconcurrency import Dispatch
import Darwin
import os
import CloudglideCore

private final class ClaudeProcessHandle: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutReadSource: DispatchSourceRead?

    func attach(process: Process, stdin: FileHandle, stdout: FileHandle) -> AsyncStream<Data> {
        // Dispatch serializes events from this source. A single consumer preserves their order
        // across the actor boundary, including the last bytes before EOF.
        let (chunks, output) = AsyncStream<Data>.makeStream()
        let source = DispatchSource.makeReadSource(fileDescriptor: stdout.fileDescriptor, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak source] in
            let chunk = stdout.availableData
            if chunk.isEmpty {
                source?.cancel()
            } else {
                output.yield(chunk)
            }
        }
        source.setCancelHandler {
            try? stdout.close()
            output.finish()
        }
        lock.withLock {
            self.process = process
            self.stdinHandle = stdin
            self.stdoutReadSource = source
        }
        source.resume()
        return chunks
    }

    var isRunning: Bool {
        lock.withLock { process?.isRunning ?? false }
    }

    func write(_ data: Data) throws {
        let h = lock.withLock { stdinHandle }
        guard let h else { throw ProviderError.invalidResponse("Claude stream-json stdin closed") }
        try h.write(contentsOf: data)
    }

    func tearDown() {
        let (proc, src, stdin) = lock.withLock {
            let r = (process, stdoutReadSource, stdinHandle)
            process = nil
            stdoutReadSource = nil
            stdinHandle = nil
            return r
        }
        src?.cancel()
        try? stdin?.close()
        if let proc, proc.isRunning {
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(300)) {
                if proc.isRunning { _ = Darwin.kill(proc.processIdentifier, SIGKILL) }
            }
        }
    }

    deinit {
        tearDown()
    }
}

/// Persistent warm `claude -p --input-format stream-json --output-format stream-json` session.
/// Keeps the Claude CLI process and system prompt warm across consecutive visual turns,
/// eliminating CLI startup overhead and maximizing Anthropic prompt-cache reuse.
public actor ClaudePersistentSession {
    public struct TurnResult: Sendable {
        public let text: String
        public let usage: TokenUsage?
    }

    private let claudePath: String
    private let model: String
    private let overrideArguments: [String]?
    private let handle = ClaudeProcessHandle()
    private var stdoutFramer = JSONLLineFramer()
    private var processGeneration = 0
    private var turnsOnCurrentProcess = 0
    private let maxTurnsPerProcess = 14
    private var turnGeneration: UInt64 = 0

    private var activeContinuation: CheckedContinuation<TurnResult, Error>?
    private var completedEarlyResult: Result<TurnResult, Error>?
    private var activeOnDelta: (@Sendable (String) -> Void)?

    public init(claudePath: String, model: String, overrideArguments: [String]? = nil) {
        self.claudePath = claudePath
        self.model = model
        self.overrideArguments = overrideArguments
    }

    deinit {
        handle.tearDown()
    }

    public func warmUp() async {
        do {
            try ensureRunning()
        } catch {
            // Best-effort warmup; `decide()` handles errors or falls back cleanly.
        }
    }

    public func shutdown() {
        processGeneration &+= 1
        failActive(ProviderError.cancelled)
        handle.tearDown()
        stdoutFramer.reset()
        turnsOnCurrentProcess = 0
        completedEarlyResult = nil
        activeOnDelta = nil
    }

    public func sendTurn(
        userText: String,
        imageBase64: String,
        timeoutSeconds: Double = 35.0,
        onDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> TurnResult {
        try Task.checkCancellation()
        if turnsOnCurrentProcess >= maxTurnsPerProcess {
            shutdown()
        }
        try ensureRunning()

        turnGeneration &+= 1
        let gen = turnGeneration
        completedEarlyResult = nil
        activeOnDelta = onDelta
        defer {
            if turnGeneration == gen {
                activeOnDelta = nil
            }
        }

        var contentBlocks: [[String: Any]] = [
            ["type": "text", "text": userText]
        ]
        if !imageBase64.isEmpty {
            contentBlocks.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": imageBase64
                ]
            ])
        }

        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": contentBlocks
            ]
        ]

        var lineData = try JSONSerialization.data(withJSONObject: payload)
        lineData.append(0x0A)
        try Task.checkCancellation()
        try handle.write(lineData)

        let result: TurnResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TurnResult, Error>) in
                if let early = self.completedEarlyResult {
                    self.completedEarlyResult = nil
                    continuation.resume(with: early)
                    return
                }
                if Task.isCancelled {
                    self.shutdown()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.activeContinuation = continuation
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    await self?.timeoutIfNeeded(generation: gen)
                }
            }
        } onCancel: {
            Task { [weak self] in
                // Interrupt immediately so no late turn result leaks into the next turn
                await self?.cancelActiveTurn(generation: gen)
            }
        }

        turnsOnCurrentProcess += 1
        return result
    }

    private func cancelActiveTurn(generation: UInt64) {
        guard generation == turnGeneration else { return }
        processGeneration &+= 1
        let cont = activeContinuation
        activeContinuation = nil
        completedEarlyResult = nil
        activeOnDelta = nil
        handle.tearDown()
        stdoutFramer.reset()
        turnsOnCurrentProcess = 0
        cont?.resume(throwing: CancellationError())
    }

    private func ensureRunning() throws {
        if handle.isRunning { return }
        handle.tearDown()

        guard FileManager.default.isExecutableFile(atPath: claudePath) else {
            throw ProviderError.binaryNotFound(claudePath)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: claudePath)
        proc.arguments = overrideArguments ?? [
            "-p", "--verbose",
            "--include-partial-messages",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--tools", "",
            "--strict-mcp-config",
            "--effort", "low",
            "--no-session-persistence",
            "--disable-slash-commands",
            "--system-prompt", DecisionPrompt.buildSystemInstructions(),
            "--model", model
        ]

        var env = ProcessInfo.processInfo.environment
        let requiredPaths = CancellableProcess.standardSearchPaths()
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (requiredPaths + existing).reduce(into: [String]()) { acc, item in
            if !item.isEmpty && !acc.contains(item) { acc.append(item) }
        }.joined(separator: ":")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        try Task.checkCancellation()
        try CancellableProcess.prepareInput(inPipe)
        try proc.run()
        processGeneration &+= 1
        let generation = processGeneration
        stdoutFramer.reset()
        turnsOnCurrentProcess = 0

        let chunks = handle.attach(
            process: proc,
            stdin: inPipe.fileHandleForWriting,
            stdout: outPipe.fileHandleForReading
        )
        Task { [weak self] in
            for await chunk in chunks {
                await self?.handleStdoutChunk(chunk, generation: generation)
            }
            await self?.handleStdoutChunk(Data(), generation: generation)
        }
    }

    private func handleStdoutChunk(_ chunk: Data, generation: Int) {
        guard generation == processGeneration else { return }
        if chunk.isEmpty {
            if let trailing = stdoutFramer.finish() { dispatchJSONLine(trailing) }
            failActive(ProviderError.processFailed(-1, "Claude persistent session disconnected"))
            handle.tearDown()
            return
        }
        for line in stdoutFramer.append(chunk) {
            dispatchJSONLine(line)
        }
    }

    private func dispatchJSONLine(_ line: Data) {
        guard !line.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String else { return }
        if type == "stream_event",
           let event = obj["event"] as? [String: Any],
           (event["type"] as? String) == "content_block_delta",
           let delta = event["delta"] as? [String: Any],
           (delta["type"] as? String) == "text_delta",
           let text = delta["text"] as? String, !text.isEmpty {
            activeOnDelta?(text)
            return
        }
        if type == "result" {
            if (obj["is_error"] as? Bool) == true {
                let err = (obj["result"] as? String) ?? "Claude stream-json error"
                finishActive(.failure(ProviderError.processFailed(1, err)))
            } else {
                let resText = (obj["result"] as? String) ?? ""
                var usage: TokenUsage?
                if let u = obj["usage"] as? [String: Any] {
                    usage = TokenUsage(
                        inputTokens: (u["input_tokens"] as? NSNumber)?.intValue ?? 0,
                        cachedInputTokens: (u["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0,
                        outputTokens: (u["output_tokens"] as? NSNumber)?.intValue ?? 0,
                        estimatedCostUSD: (obj["total_cost_usd"] as? NSNumber)?.doubleValue
                    )
                }
                if resText.isEmpty {
                    finishActive(.failure(ProviderError.invalidResponse("Claude CLI returned empty result")))
                } else {
                    finishActive(.success(TurnResult(text: resText, usage: usage)))
                }
            }
        }
    }

    private func finishActive(_ result: Result<TurnResult, Error>) {
        if let cont = activeContinuation {
            activeContinuation = nil
            cont.resume(with: result)
        } else {
            completedEarlyResult = result
        }
    }

    private func failActive(_ error: Error) {
        if let cont = activeContinuation {
            activeContinuation = nil
            cont.resume(throwing: error)
        }
    }

    private func timeoutIfNeeded(generation: UInt64) {
        guard generation == turnGeneration else { return }
        if let cont = activeContinuation {
            activeContinuation = nil
            activeOnDelta = nil
            processGeneration &+= 1
            handle.tearDown()
            stdoutFramer.reset()
            turnsOnCurrentProcess = 0
            cont.resume(throwing: ProviderError.processFailed(-1, "Claude persistent turn timed out"))
        }
    }
}

/// Model adapter using Claude Code CLI (`claude -p --input-format stream-json --output-format stream-json`)
/// with persistent warm session reuse, inline base64 JPEG vision, and `--tools ""` for pure desktop planning.
public final class ClaudeSubscriptionProvider: ModelProvider, Sendable {
    public let model: String
    private let claudePath: String
    private let persistentSession: ClaudePersistentSession

    public var capabilities: ProviderCapabilities {
        ProviderCapabilities(
            providerID: "claude-subscription",
            displayName: "Claude Code (claude.ai Subscription)",
            authMode: .subscriptionCLI,
            streamingAudioInput: false,
            streamingAudioOutput: false,
            streamingVideoInput: false,
            supportsImages: true,
            supportsTools: true,
            supportsStructuredOutput: true,
            supportsCancellation: true,
            recommendedPipeline: .hybridProgressiveCascaded,
            defaultModel: model,
            availableModels: ["sonnet", "haiku", "opus"],
            notes: "Persistent warm Claude Code CLI stream-json session with inline base64 JPEG vision, strict MCP exclusion, and prompt caching. Requires an active claude.ai subscription or Anthropic API key."
        )
    }

    public init(model: String = "sonnet", claudePath: String? = nil) {
        self.model = model
        let resolved = claudePath ?? CancellableProcess.findExecutable("claude") ?? "\(NSHomeDirectory())/.local/bin/claude"
        self.claudePath = resolved
        self.persistentSession = ClaudePersistentSession(claudePath: resolved, model: model)
    }

    public func warmUp() async {
        await persistentSession.warmUp()
    }

    public func shutdown() async {
        await persistentSession.shutdown()
    }

    public func healthCheck() async -> ProviderHealth {
        guard FileManager.default.isExecutableFile(atPath: claudePath) else {
            return ProviderHealth(providerID: capabilities.providerID, available: false, reason: "claude CLI not found", capabilities: capabilities)
        }
        do {
            let res = try await CancellableProcess.run(executablePath: claudePath, arguments: ["auth", "status"], timeoutSeconds: 8.0)
            guard let data = res.stdout.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let loggedIn = obj["loggedIn"] as? Bool, loggedIn else {
                return ProviderHealth(providerID: capabilities.providerID, available: false, reason: "Not logged in to Claude CLI", capabilities: capabilities)
            }
            let tier = (obj["planTier"] as? String) ?? (obj["subscriptionType"] as? String) ?? "unknown"
            return ProviderHealth(
                providerID: capabilities.providerID,
                available: true,
                reason: "CLI logged in (tier: \(tier)); persistent warm stream-json ready",
                capabilities: capabilities
            )
        } catch {
            return ProviderHealth(providerID: capabilities.providerID, available: false, reason: error.localizedDescription, capabilities: capabilities)
        }
    }

    public func decide(context: TurnContext) async throws -> ModelDecision {
        try await decideStreaming(context: context, onChunk: { _ in })
    }

    public func decideStreaming(
        context: TurnContext,
        onChunk: @escaping @Sendable (StreamingDecisionChunk) async -> Void
    ) async throws -> ModelDecision {
        guard FileManager.default.isExecutableFile(atPath: claudePath) else {
            throw ProviderError.binaryNotFound(claudePath)
        }
        let b64 = context.frame.jpegData.base64EncodedString()
        let userPrompt = DecisionPrompt.buildUserPrompt(context: context)

        // Primary path: persistent warm stream-json session with ordered incremental streaming
        do {
            let (deltas, input) = AsyncStream<String>.makeStream()
            async let delivery: Void = Self.deliver(deltas, to: onChunk)
            defer { input.finish() }
            let result = try await persistentSession.sendTurn(
                userText: userPrompt,
                imageBase64: b64,
                onDelta: { input.yield($0) }
            )
            input.finish()
            await delivery
            return try DecisionPrompt.parseDecision(from: result.text, usage: result.usage)
        } catch is CancellationError {
            throw CancellationError()
        } catch ProviderError.cancelled {
            throw ProviderError.cancelled
        } catch {
            await persistentSession.shutdown()
            return try await decideOneShot(context: context, imageBase64: b64)
        }
    }

    private static func deliver(
        _ deltas: AsyncStream<String>,
        to onChunk: @Sendable (StreamingDecisionChunk) async -> Void
    ) async {
        var parser = StreamingDecisionParser()
        for await delta in deltas {
            for chunk in parser.feed(delta) {
                guard !Task.isCancelled else { return }
                await onChunk(chunk)
            }
        }
    }

    private func decideOneShot(context: TurnContext, imageBase64: String) async throws -> ModelDecision {
        let fullText = """
        \(DecisionPrompt.buildSystemInstructions())

        \(DecisionPrompt.buildUserPrompt(context: context))
        """

        let payload: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": [
                    ["type": "text", "text": fullText],
                    [
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": imageBase64
                        ]
                    ]
                ]
            ]
        ]

        var stdinData = try JSONSerialization.data(withJSONObject: payload)
        stdinData.append(0x0A)

        let args = [
            "-p", "--verbose",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--tools", "",
            "--strict-mcp-config",
            "--effort", "low",
            "--no-session-persistence",
            "--disable-slash-commands",
            "--model", model
        ]

        let output = try await CancellableProcess.run(
            executablePath: claudePath,
            arguments: args,
            stdinData: stdinData
        )

        var textReply = ""
        var usage: TokenUsage?
        var errorDetail: String?

        for line in output.stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "result" {
                if (obj["is_error"] as? Bool) == true, let err = obj["result"] as? String {
                    errorDetail = err
                } else if let resText = obj["result"] as? String, !resText.isEmpty {
                    textReply = resText
                }
                if let u = obj["usage"] as? [String: Any] {
                    usage = TokenUsage(
                        inputTokens: (u["input_tokens"] as? NSNumber)?.intValue ?? 0,
                        cachedInputTokens: (u["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0,
                        outputTokens: (u["output_tokens"] as? NSNumber)?.intValue ?? 0,
                        estimatedCostUSD: (obj["total_cost_usd"] as? NSNumber)?.doubleValue
                    )
                }
            }
        }

        if let errorDetail {
            throw ProviderError.processFailed(output.exitCode, errorDetail)
        }
        if output.exitCode != 0 {
            throw ProviderError.processFailed(output.exitCode, output.stderr.isEmpty ? output.stdout : output.stderr)
        }
        guard !textReply.isEmpty else {
            throw ProviderError.invalidResponse("Claude CLI returned empty result")
        }
        return try DecisionPrompt.parseDecision(from: textReply, usage: usage)
    }
}
