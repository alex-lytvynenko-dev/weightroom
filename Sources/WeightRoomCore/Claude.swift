import Foundation

enum Backend: String {
    case cli  // your Claude Pro/Max login, through the `claude` command
    case api  // an Anthropic API key
}

/// Asks Claude, through whichever connection is configured.
final class Claude {
    let settings: Settings
    let keychain = Keychain()

    init(settings: Settings) { self.settings = settings }

    // MARK: Configuration

    /// The connection in use: environment, then Setup, then whatever is available.
    var backend: Backend {
        let wanted = Shell.env("WEIGHTROOM_BACKEND") ?? settings.backend ?? ""
        return Backend(rawValue: wanted.lowercased()) ?? (hasCommand ? .cli : .api)
    }

    var hasCommand: Bool { Shell.which("claude") != nil }

    /// Whether Claude can be asked at all with the selected connection.
    var isAvailable: Bool { backend == .cli ? hasCommand : !keychain.key().isEmpty }

    private var modelOverride: String? { Shell.env("WEIGHTROOM_MODEL") }

    var isOverriddenByEnvironment: Bool { Shell.env("WEIGHTROOM_BACKEND") != nil || modelOverride != nil }

    /// "manual" is Check now (and hand-overs); anything else is an automatic check.
    func model(for trigger: String) -> String {
        modelOverride ?? (trigger == "manual" ? settings.modelManual : settings.modelAuto)
    }

    /// An automatic check hands over to the Check now model when it flagged the case as complicated.
    func shouldEscalate(trigger: String, usedModel: String, analysis: Analysis) -> Bool {
        trigger != "manual" && settings.escalateAuto && analysis.escalate && modelOverride == nil
            && usedModel != model(for: "manual") && budgetBlock() == nil
    }

    /// Why no more money may be spent this month, or nil.
    func budgetBlock() -> String? {
        let cap = settings.monthlyCapUSD
        guard backend == .api, cap > 0 else { return nil }
        let spent = Ledger.monthSpend()
        guard spent >= cap else { return nil }
        return "the monthly API cap of $\(cap.fixed(2)) is reached ($\(spent.fixed(2)) spent this month)"
    }

    // MARK: Requests

    func ask(_ context: JSON, model: String) throws -> (text: String, usage: TokenUsage) {
        let question = context.serialized(indent: 1)
        return backend == .cli
            ? try askCommand(question, model: model)
            : try askAPI(system: Prompt.system, question: question, maxTokens: 1500, model: model)
    }

    /// One tiny Haiku call (a fraction of a cent) to prove the saved key works.
    func testKey() -> JSON {
        do {
            let usage = try askAPI(system: "Reply with the single word: ok", question: "ping", maxTokens: 8,
                                   model: "claude-haiku-5-5").usage
            Ledger.record(usage, trigger: "key_test")
            return ["ok": true, "cost_usd": JSON(usage.costUSD)]
        } catch {
            return ["ok": false, "error": .string(error.localizedDescription)]
        }
    }

    /// Run Claude Code headlessly so the call is billed to the logged-in subscription.
    private func askCommand(_ question: String, model: String) throws -> (text: String, usage: TokenUsage) {
        guard let command = Shell.which("claude") else { throw Failure("the claude command was not found") }
        var environment = ProcessInfo.processInfo.environment
        environment["ANTHROPIC_API_KEY"] = nil  // a key would switch to API billing
        if environment["USER"] == nil { environment["USER"] = NSUserName() }  // needed to find the keychain login

        let result = try Shell.run(
            [command, "-p", "--system-prompt", Prompt.system, "--tools", "", "--no-session-persistence",
             "--disable-slash-commands", "--strict-mcp-config", "--output-format", "json", "--model", model],
            input: question, timeout: 90, environment: environment, directory: FileManager.default.temporaryDirectory)
        if result.timedOut {
            throw Failure("the claude CLI did not answer within 90 s (a macOS keychain prompt may be "
                + "waiting for approval; try running `claude` once in Terminal)")
        }
        return try Claude.parseCommandOutput(result, model: model)
    }

    static func parseCommandOutput(_ result: Shell.Result, model: String) throws -> (text: String, usage: TokenUsage) {
        let reply = try? JSON.parse(result.stdout)
        let text = reply?["result"]?.string ?? ""
        let output = text.isEmpty ? (result.stdout.isEmpty ? result.stderr : result.stdout).trimmed : text
        if output.lowercased().contains("not logged in") || output.contains("/login") {
            throw Failure("the claude CLI is not logged in: run `claude` in Terminal and sign in")
        }
        guard result.status == 0, let reply, !(reply["is_error"]?.isTruthy ?? false), !text.trimmed.isEmpty else {
            throw Failure("claude CLI failed: \(output.isEmpty ? String(result.status) : output.limited(to: 200))")
        }
        let (input, out) = tokens(reply["usage"])
        return (text, TokenUsage(backend: .cli, model: model, input: input, output: out, costUSD: nil,
                                 apiEquivalentUSD: reply["total_cost_usd"] ?? .null))
    }

    private func askAPI(system: String, question: String, maxTokens: Int, model: String) throws -> (text: String, usage: TokenUsage) {
        let key = keychain.key()
        guard !key.isEmpty else { throw Failure("no API key saved: add one in Setup") }
        let address = Shell.env("WEIGHTROOM_API_URL") ?? "https://api.anthropic.com/v1/messages"
        guard let url = URL(string: address) else { throw Failure("could not reach the Anthropic API: bad address \(address)") }

        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: JSON = ["model": .string(model), "max_tokens": .int(maxTokens), "system": .string(system),
                          "messages": [["role": "user", "content": .string(question)]]]
        request.httpBody = Data(body.serialized().utf8)

        let reply: (status: Int, body: Data)
        do {
            reply = try HTTP.send(request)
        } catch {
            throw Failure("could not reach the Anthropic API: \(error.localizedDescription)")
        }
        guard (200..<300).contains(reply.status) else {
            throw Failure("API error \(reply.status): \(String(decoding: reply.body, as: UTF8.self).limited(to: 200))")
        }
        let data = try JSON.parse(reply.body)
        let text = (data["content"]?.array ?? []).filter { $0["type"]?.string == "text" }
            .compactMap { $0["text"]?.string }.joined().trimmed
        guard !text.isEmpty else { throw Failure("empty response") }
        let (input, output) = Claude.tokens(data["usage"])
        let cost = ClaudeModel.find(model)?.cost(input: Double(input), output: Double(output)) ?? 0
        return (text, TokenUsage(backend: .api, model: model, input: input, output: output, costUSD: cost, apiEquivalentUSD: nil))
    }

    private static func tokens(_ usage: JSON?) -> (input: Int, output: Int) {
        func count(_ key: String) -> Int { Int(usage?[key]?.number ?? 0) }
        return (count("input_tokens") + count("cache_creation_input_tokens") + count("cache_read_input_tokens"),
                count("output_tokens"))
    }
}
