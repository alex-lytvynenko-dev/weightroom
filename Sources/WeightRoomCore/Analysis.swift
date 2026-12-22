import Foundation

public enum Level: String, Comparable {
    case ok, caution
    case actNow = "act_now"

    var rank: Int { self == .ok ? 0 : self == .caution ? 1 : 2 }
    public static func < (a: Level, b: Level) -> Bool { a.rank < b.rank }

    public var label: String { self == .ok ? "OK" : self == .caution ? "Caution" : "Act now" }
}

/// The verdict shown to the user, written by Claude or by the local rules.
public struct Analysis {
    struct Change {
        var direction: String  // better, worse or neutral
        var text: String
    }

    public struct Action {
        public var title: String
        var why: String
        var freesGB: Double?
        var command: String?
    }

    public var level: Level
    public var trend: String
    public var headline: String
    var summary: String
    var changes: [Change]
    public var actions: [Action]
    var modelVerdict: String
    var modelNote: String
    var afterActionsGB: Double?
    var escalate = false
    var escalateReason = ""

    var json: JSON {
        ["level": .string(level.rawValue), "trend": .string(trend), "headline": .string(headline),
         "summary": .string(summary),
         "changes": .array(changes.map { ["direction": .string($0.direction), "text": .string($0.text)] }),
         "actions": .array(actions.map {
             ["title": .string($0.title), "why": .string($0.why), "frees_gb": JSON($0.freesGB), "command": JSON($0.command)]
         }),
         "model": ["verdict": .string(modelVerdict), "note": .string(modelNote)],
         "after_actions_available_gb": JSON(afterActionsGB),
         "escalate": .bool(escalate), "escalate_reason": .string(escalateReason)]
    }
}

// MARK: - From Claude's reply

extension Analysis {
    /// Coerce Claude's JSON into the shape the dashboard expects: unknown values become safe defaults,
    /// long texts are cut, and malformed list items are dropped.
    init(cleaning d: JSON) {
        func pick(_ value: JSON?, _ allowed: [String], _ fallback: String) -> String {
            value?.string.flatMap { allowed.contains($0) ? $0 : nil } ?? fallback
        }
        func text(_ value: JSON?, _ limit: Int) -> String { (value?.text ?? "").limited(to: limit) }
        func truthy(_ value: JSON?) -> Bool { value?.isTruthy ?? false }

        level = d["level"]?.string.flatMap(Level.init) ?? .caution
        trend = pick(d["trend"], ["improving", "stable", "worsening", "first_check"], "stable")
        let line = text(d["headline"], 140)
        headline = line.isEmpty ? "Analysis complete" : line
        summary = text(d["summary"], 800)
        changes = (d["changes"]?.array ?? []).filter { truthy($0["text"]) }.prefix(8).map {
            Change(direction: pick($0["direction"], ["better", "worse", "neutral"], "neutral"), text: text($0["text"], 300))
        }
        actions = (d["actions"]?.array ?? []).filter { truthy($0["title"]) }.prefix(7).map {
            Action(title: text($0["title"], 120), why: text($0["why"], 300), freesGB: $0["frees_gb"]?.number?.rounded(1),
                   command: truthy($0["command"]) ? text($0["command"], 300) : nil)
        }
        modelVerdict = pick(d["model"]?["verdict"], ["safe", "tight", "wont_fit", "no_model"], "no_model")
        modelNote = text(d["model"]?["note"], 300)
        afterActionsGB = d["after_actions_available_gb"]?.number?.rounded(1)
        escalate = d["escalate"]?.bool == true
        escalateReason = truthy(d["escalate_reason"]) ? text(d["escalate_reason"], 200) : ""
    }

    /// Find the JSON object in a reply, tolerating code fences and text around it.
    init(reply: String) throws {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end else {
            throw Failure("no JSON object in reply")
        }
        self.init(cleaning: try JSON.parse(String(reply[start...end])))
    }
}

// MARK: - From local rules

extension Analysis {
    /// Rule-based analysis used when Claude cannot be reached. Same shape as Claude's.
    static func local(_ s: Sample, delta: Delta?, topApps: [(name: String, gb: Double)], watched: [String],
                      vms: [VirtualMachine], plan: Fit?) -> Analysis {
        var changes: [Change] = []
        if let delta {
            if abs(delta.availGB) >= 0.3 {
                let up = delta.availGB > 0
                changes.append(Change(direction: up ? "better" : "worse",
                                      text: "Available memory \(up ? "up" : "down") \(abs(delta.availGB).fixed(1)) GB"))
            }
            if abs(delta.swapUsedGB) >= 0.1 {
                let up = delta.swapUsedGB > 0
                changes.append(Change(direction: up ? "worse" : "better",
                                      text: "Swap \(up ? "grew" : "shrank") by \(abs(delta.swapUsedGB).fixed(1)) GB"))
            }
            for app in delta.apps.prefix(4) {
                let up = app.deltaGB > 0
                changes.append(Change(direction: up ? "worse" : "better",
                                      text: "\(app.name) \(up ? "grew" : "shrank") \(abs(app.deltaGB).fixed(1)) GB"))
            }
        }

        // The most recently listed VM comes first, then the watched apps by size.
        let suspend = vms.filter { $0.state == "running" }.reversed().map {
            Action(title: "Suspend VM \($0.name)", why: "Assigned \($0.ramGB) GB", freesGB: $0.ramGB,
                   command: "prlctl suspend \"\($0.name)\"")
        }
        let quit = topApps.filter { watched.contains($0.name) }.prefix(4).map {
            Action(title: "Quit or trim \($0.name)", why: "Uses about \($0.gb) GB", freesGB: $0.gb, command: nil)
        }

        let headline = s.reasons.prefix(2).joined(separator: "; ")
        let verdict: String
        switch plan?.verdict {
        case .safe: verdict = "safe"
        case .tight: verdict = "tight"
        case .willSwap, .exceedsGPULimit: verdict = "wont_fit"
        case nil: verdict = "no_model"
        }
        return Analysis(
            level: s.status.level, trend: "stable",
            headline: headline.prefix(1).uppercased() + headline.dropFirst().lowercased(),
            summary: "Rule-based summary (Claude was not available for this check).",
            changes: changes, actions: Array((suspend + quit).prefix(5)), modelVerdict: verdict,
            modelNote: plan.map { "Needs ~\($0.needGB) GB, \(s.availGB.rounded(2)) GB available" } ?? "",
            afterActionsGB: nil)
    }
}

// MARK: - A finished check

/// One entry of the check history. The stored JSON is kept as it is, so that entries written by older
/// versions reach the dashboard unchanged; the fields used by the monitor are read out once.
public struct Check {
    let json: JSON
    public let t: Double
    let trigger: String
    let snapshot: Snapshot
    public let analysis: Analysis

    init?(_ json: JSON) {
        guard let t = json["t"]?.number, let trigger = json["trigger"]?.string,
              let snapshot = json["snapshot"].flatMap(Snapshot.init), let analysis = json["analysis"] else { return nil }
        self.json = json
        self.t = t
        self.trigger = trigger
        self.snapshot = snapshot
        self.analysis = Analysis(cleaning: analysis)
    }

    init(t: Double, trigger: String, source: String, error: String?, usage: JSON, model: String,
         escalatedFrom: JSON, snapshot: Snapshot, delta: Delta?, analysis: Analysis, modelGB: Double) {
        self.t = t
        self.trigger = trigger
        self.snapshot = snapshot
        self.analysis = analysis
        json = ["id": .int(Int(t * 1000)), "t": .double(t), "trigger": .string(trigger), "source": .string(source),
                "error": JSON(error), "usage": usage, "model": .string(model), "escalated_from": escalatedFrom,
                "snapshot": snapshot.json, "delta": delta?.json ?? .null, "analysis": analysis.json,
                "model_gb": .double(modelGB)]
    }

    /// The short form shown in the timeline.
    var brief: JSON {
        ["id": json["id"] ?? .null, "t": .double(t), "trigger": .string(trigger), "source": json["source"] ?? .null,
         "level": .string(analysis.level.rawValue), "trend": .string(analysis.trend), "headline": .string(analysis.headline)]
    }
}
