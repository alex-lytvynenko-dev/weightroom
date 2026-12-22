import Foundation

/// Tokens and cost of one request to Claude.
struct TokenUsage {
    var backend: Backend
    var model: String
    var input, output: Int
    var costUSD: Double?
    var apiEquivalentUSD: JSON?  // what the claude command says this would have cost through the API

    var json: JSON {
        var j: JSON = ["backend": .string(backend.rawValue), "model": .string(model), "in": .int(input),
                       "out": .int(output), "cost_usd": JSON(costUSD)]
        if let apiEquivalentUSD { j["api_equivalent_usd"] = apiEquivalentUSD }
        return j
    }
}

/// The usage ledger: one line per request, token counts only.
enum Ledger {
    struct Entry {
        var t: Double
        var backend: String?
        var input, output, costUSD: Double

        init(_ j: JSON) {
            t = j["t"]?.number ?? 0
            backend = j["backend"]?.string
            input = j["in"]?.number ?? 0
            output = j["out"]?.number ?? 0
            costUSD = j["cost_usd"]?.number ?? 0
        }
    }

    static func record(_ usage: TokenUsage, trigger: String, escalated: Bool = false) {
        var line: JSON = ["t": .double(now()), "trigger": .string(trigger)]
        if escalated { line["escalated"] = true }
        for (key, value) in usage.json.object?.pairs ?? [] { line[key] = value }
        Paths.append(line.serialized(), to: Paths.usage)
    }

    static func read() -> [Entry] { Paths.readLines(Paths.usage).map(Entry.init) }

    /// Dollars billed through the API since the first of the month.
    static func monthSpend(_ entries: [Entry] = read()) -> Double {
        let start = startOfMonth()
        return entries.filter { $0.backend == "api" && $0.t >= start }.reduce(0) { $0 + $1.costUSD }
    }
}

/// Averages from the ledger, the basis of the cost estimate.
struct UsageStats {
    struct Average {
        var samples = 0
        var input, output: Double?

        init(_ entries: ArraySlice<Ledger.Entry>) {
            samples = entries.count
            guard samples > 0 else { return }
            input = entries.reduce(0) { $0 + $1.input } / Double(samples)
            output = entries.reduce(0) { $0 + $1.output } / Double(samples)
        }
    }

    var monthSpend = 0.0
    var monthChecks = 0
    var api = Average([]), cli = Average([])
    var perDay: Double?

    init() {}

    init(_ entries: [Ledger.Entry]) {
        monthSpend = Ledger.monthSpend(entries).rounded(4)
        let start = startOfMonth()
        monthChecks = entries.filter { $0.t >= start }.count
        api = Average(entries.filter { $0.backend == "api" }.suffix(30))
        cli = Average(entries.filter { $0.backend == "cli" }.suffix(30))
        let day = 86400.0, week = entries.filter { $0.t > now() - 7 * day }
        if week.count >= 3 {
            perDay = (Double(week.count) / min(max((now() - week[0].t) / day, 1), 7)).rounded(1)
        }
    }

    var json: JSON {
        ["month_spend": .double(monthSpend), "month_checks": .int(monthChecks),
         "api_avg_in": JSON(api.input), "api_avg_out": JSON(api.output), "api_samples": .int(api.samples),
         "cli_avg_in": JSON(cli.input), "cli_avg_out": JSON(cli.output), "cli_samples": .int(cli.samples),
         "per_day": JSON(perDay)]
    }

    /// Typical size of one check, used until real usage has been measured.
    private static let typicalTokens = (input: 2600.0, output: 800.0)

    /// Monthly cost per model if the work were billed through the API.
    func estimates(dailyLimit: Int) -> JSON {
        let measured = api.samples >= 3
        let input = measured ? api.input ?? 0 : UsageStats.typicalTokens.input
        let output = measured ? api.output ?? 0 : UsageStats.typicalTokens.output
        let rows = ClaudeModel.all.map { model -> JSON in
            let each = model.cost(input: input, output: output)
            let yours = perDay.flatMap { $0 > 0 ? each * $0 * 30 : nil }
            return ["id": .string(model.id), "label": .string(model.label), "per_check": .double(each),
                    "light": .double(each * 2 * 30), "typical": .double(each * 8 * 30),
                    "limit": .double(each * Double(dailyLimit) * 30), "yours": JSON(yours)]
        }
        return ["rows": .array(rows), "tokens_in": .int(Int(input.rounded(.toNearestOrEven))),
                "tokens_out": .int(Int(output.rounded(.toNearestOrEven))), "measured": .bool(measured)]
    }
}
