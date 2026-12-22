import Foundation

/// Claude models offered in Setup.
struct ClaudeModel {
    var id, label: String
    var input, output: Double  // $ per million tokens
    var note: String

    // From platform.claude.com/docs/en/about-claude/pricing
    static let priceSource = "Anthropic pricing page, December 2026"
    static let all = [
        ClaudeModel(id: "claude-haiku-5-5", label: "Haiku 5.5", input: 0.10, output: 0.50, note: "Fastest and by far the cheapest."),
        ClaudeModel(id: "claude-sonnet-5-5", label: "Sonnet 5.5", input: 2.0, output: 10.0, note: "Balanced quality and cost."),
        ClaudeModel(id: "claude-opus-5-5", label: "Opus 5.5", input: 4.0, output: 20.0, note: "More thorough reasoning."),
        ClaudeModel(id: "claude-fable-5-2", label: "Fable 5.2", input: 8.0, output: 40.0, note: "Most capable; premium price."),
    ]

    static func find(_ id: String) -> ClaudeModel? { all.first { $0.id == id } }
    static func label(_ id: String) -> String { find(id)?.label ?? id }

    func cost(input tokensIn: Double, output tokensOut: Double) -> Double {
        (tokensIn * input + tokensOut * output) / 1e6
    }

    var json: JSON {
        ["id": .string(id), "label": .string(label), "in": .double(input), "out": .double(output), "note": .string(note)]
    }
}

/// User settings, stored as JSON next to the check history.
public final class Settings {
    static let defaults: OrderedMap<JSON> = [
        "backend": .null,  // "cli" (subscription) or "api"; null = cli when the claude command exists
        // Automatic checks read a short, pre-digested snapshot: the cheap model is enough, and it hands
        // over to the "Check now" model when it judges the situation complicated (escalate_auto).
        "model_auto": "claude-haiku-5-5", "model_manual": "claude-sonnet-5-5", "escalate_auto": true,
        "sensitivity": "normal", "min_gap_minutes": 5.0, "daily_limit": 20, "monthly_cap_usd": 5.0,
        "watched_apps": ["Claude", "Cursor", "Google Chrome", "Warp", "WhatsApp", "Parallels Desktop"],
        "overhead_gb": 2.0, "gpu_limit_gb": .null, "usual_models": [],
        "notify_level": "caution", "quiet_start": "", "quiet_end": "",
        "menubar_style": "dot",  // "dot" = just the coloured dot (narrowest), "gb" = dot plus free GB
    ]

    private let lock = NSLock()
    private var values = Settings.defaults

    public init() {}

    private func value(_ key: String) -> JSON {
        lock.lock()
        defer { lock.unlock() }
        return values[key] ?? .null
    }

    private func text(_ key: String) -> String { value(key).string ?? "" }
    private func number(_ key: String) -> Double { value(key).number ?? 0 }

    var backend: String? { value("backend").string }
    var modelAuto: String { text("model_auto") }
    var modelManual: String { text("model_manual") }
    var escalateAuto: Bool { value("escalate_auto").bool ?? false }
    var sensitivity: Sensitivity { Sensitivity(rawValue: text("sensitivity")) ?? .normal }
    var minGapMinutes: Double { number("min_gap_minutes") }
    public var dailyLimit: Int { Int(number("daily_limit")) }
    var monthlyCapUSD: Double { number("monthly_cap_usd") }
    var watchedApps: [String] { (value("watched_apps").array ?? []).compactMap(\.string) }
    var overheadGB: Double { number("overhead_gb") }
    var gpuLimitGB: Double? { value("gpu_limit_gb").number }
    var notifyLevel: String { text("notify_level") }
    var quietHours: (start: String, end: String) { (text("quiet_start"), text("quiet_end")) }
    public var showsFreeMemoryInMenuBar: Bool { text("menubar_style") == "gb" }

    var json: JSON {
        lock.lock()
        defer { lock.unlock() }
        return .object(values)
    }

    /// Read the saved settings. Values that are no longer valid fall back to their defaults.
    public func load() {
        guard let data = try? Data(contentsOf: Paths.settings), let saved = try? JSON.parse(data).object else { return }
        for (key, value) in saved.pairs where Settings.defaults[key] != nil {
            if let clean = try? Settings.clean(key, value) { set([(key, clean)]) }
        }
    }

    /// Change values for this run only (command-line flags).
    public func override(_ changes: [String: Double?]) throws {
        for case let (key, value?) in changes { set([(key, try Settings.clean(key, .double(value)))]) }
    }

    /// Validate and save a change from Setup. Nothing changes when any value is invalid.
    func update(_ patch: JSON) throws {
        guard let patch = patch.object else { throw Failure("settings must be a JSON object") }
        set(try patch.pairs.filter { Settings.defaults[$0.key] != nil }.map { ($0.key, try Settings.clean($0.key, $0.value)) })
        do {
            try FileManager.default.createDirectory(at: Paths.data, withIntermediateDirectories: true)
            try Data(json.serialized(indent: 1).utf8).write(to: Paths.settings, options: .atomic)
        } catch {
            throw Failure("could not save settings: \(error.localizedDescription)")
        }
    }

    /// Validate values and use them without saving.
    func setForTesting(_ changes: [(String, JSON)]) throws {
        set(try changes.map { ($0.0, try Settings.clean($0.0, $0.1)) })
    }

    private func set(_ changes: [(String, JSON)]) {
        lock.lock()
        defer { lock.unlock() }
        for (key, value) in changes { values[key] = value }
    }
}

// MARK: - Validation

extension Settings {
    private static let timeOfDay = Pattern("([01][0-9]|2[0-3]):[0-5][0-9]")

    static func clean(_ key: String, _ value: JSON) throws -> JSON {
        func number(_ low: Double, _ high: Double) throws -> Double { try inRange(value, low, high, key) }
        func choice(_ allowed: [String], _ message: String) throws -> JSON {
            guard let text = value.string, allowed.contains(text) else { throw Failure(message) }
            return value
        }

        switch key {
        case "backend":
            return try choice(["cli", "api"], "backend must be cli or api")
        case "model_auto", "model_manual":
            return try choice(ClaudeModel.all.map(\.id), "unknown model")
        case "escalate_auto":
            guard value.bool != nil else { throw Failure("escalate_auto must be true or false") }
            return value
        case "sensitivity":
            return try choice(Sensitivity.allCases.map(\.rawValue), "sensitivity must be calm, normal or eager")
        case "min_gap_minutes":
            return .double(try number(1, 240))
        case "daily_limit":
            return .int(Int(try number(1, 500)))
        case "monthly_cap_usd":
            return .double(try number(0, 10000))
        case "overhead_gb":
            return .double(try number(0, 64))
        case "gpu_limit_gb":
            return value.isTruthy ? .double(try number(1, 512)) : .null
        case "watched_apps":
            let names = try list(value, key).map { $0.text.trimmed.limited(to: 60) }.filter { !$0.isEmpty }
            return JSON(Array(names.prefix(30)))
        case "usual_models":
            return .array(try list(value, key).prefix(20).compactMap { model -> JSON? in
                guard model.object != nil else { throw Failure("usual_models must be a list of names and sizes") }
                let name = (model["name"]?.text ?? "").trimmed.limited(to: 60)
                if name.isEmpty { return nil }
                let gb = try inRange(model["gb"] ?? .null, 0.1, 512, "model size").rounded(1)
                return ["name": .string(name), "gb": .double(gb)]
            })
        case "notify_level":
            return try choice(["off", "act_now", "caution"], "notify_level must be off, act_now or caution")
        case "menubar_style":
            return try choice(["dot", "gb"], "menubar_style must be dot or gb")
        case "quiet_start", "quiet_end":
            if value.isNull || value.string == "" { return "" }
            guard timeOfDay.matchesAll(of: value.text) else { throw Failure("\(key) must look like 22:30") }
            return .string(value.text)
        default:
            throw Failure("unknown setting \(key)")
        }
    }

    private static func inRange(_ value: JSON, _ low: Double, _ high: Double, _ name: String) throws -> Double {
        guard let number = value.lenientNumber else { throw Failure("\(name) must be a number") }
        guard low <= number, number <= high else {
            throw Failure("\(name) must be between \(low.short) and \(high.short)")
        }
        return number
    }

    private static func list(_ value: JSON, _ name: String) throws -> [JSON] {
        if !value.isTruthy { return [] }
        guard let items = value.array else { throw Failure("\(name) must be a list") }
        return items
    }
}
