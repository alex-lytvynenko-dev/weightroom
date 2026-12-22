import Foundation
import Testing
@testable import WeightRoomCore

/// Compares results with `golden.json`, recorded from the original Python version on the same inputs.
/// They pin down rounding and wording, which end up in saved files or in front of Claude.
struct GoldenTests {
    private static let golden: JSON = {
        let url = Bundle.module.url(forResource: "golden", withExtension: "json")!
        return try! JSON.parse(Data(contentsOf: url))
    }()

    private func cases(_ name: String) -> [JSON] { Self.golden[name]!.array! }

    /// Numbers compare by value (5 equals 5.0); everything else must match exactly.
    private func assertSame(_ actual: JSON, _ expected: JSON, _ context: String = "",
                            at location: SourceLocation = #_sourceLocation) {
        #expect(normal(actual).serialized() == normal(expected).serialized(), "\(context)", sourceLocation: location)
    }

    private func normal(_ j: JSON) -> JSON {
        switch j {
        case .int(let i): return .double(Double(i))
        case .array(let a): return .array(a.map(normal))
        case .object(let o): return .object(OrderedMap(o.pairs.map { ($0.key, normal($0.value)) }.sorted { $0.0 < $1.0 }))
        default: return j
        }
    }

    private func sample(_ j: JSON) -> Sample {
        var s = Sample()
        s.totalGB = j["total_gb"]!.number!
        s.availGB = j["avail_gb"]!.number!
        s.swapUsedGB = j["swap_used_gb"]!.number!
        s.swapOutMBs = j["swapout_mbs"]!.number!
        s.swapInMBs = j["swapin_mbs"]!.number!
        s.pressure = Int(j["pressure"]!.number!)
        (s.status, s.reasons) = classify(s)
        return s
    }

    private func numbers(_ j: JSON) -> [Double] { j.array!.map { $0.number! } }

    @Test func classification() {
        for c in cases("classify") {
            let s = sample(c["in"]!)
            assertSame([.string(s.status.rawValue), JSON(s.reasons)], c["out"]!)
        }
    }

    @Test func fit() {
        for c in cases("fit") {
            let a = numbers(c["args"]!)
            assertSame(Fit(sample(c["in"]!), modelGB: a[0], overheadGB: a[1], gpuGB: a[2])?.json ?? .null, c["out"]!)
        }
    }

    @Test func changesAndTriggers() {
        for c in cases("diff") {
            let delta = Delta(from: Snapshot(c["from"]!)!, to: Snapshot(c["to"]!)!)
            // Apps with equal changes may come in any order.
            assertSame(sortingApps(delta.json), sortingApps(c["out"]!))
            for level in Sensitivity.allCases {
                assertSame(JSON(autoTriggers(delta, level)), c["triggers"]![level.rawValue]!)
            }
        }
    }

    private func sortingApps(_ j: JSON) -> JSON {
        var j = j
        j["apps_changed"] = .array(j["apps_changed"]!.array!.sorted { $0["app"]!.string! < $1["app"]!.string! })
        return j
    }

    @Test func snapshotRoundTrip() {
        for c in cases("diff") { assertSame(Snapshot(c["from"]!)!.json, c["from"]!) }
    }

    @Test func cleaningClaudesReply() {
        for c in cases("clean") { assertSame(Analysis(cleaning: c["in"]!).json, c["out"]!) }
        for c in cases("reply") {
            assertSame((try? Analysis(reply: c["in"]!.string!))?.json ?? .null, c["out"]!, c["in"]!.string!)
        }
    }

    @Test func ruleBasedAnalysis() {
        for c in cases("local") {
            let s = sample(c["sample"]!), a = numbers(c["fit"]!)
            let delta = Snapshot(c["from"]!).map { Delta(from: $0, to: Snapshot(c["to"]!)!) }
            let vms = c["vms"]!.array!.map {
                VirtualMachine(name: $0["name"]!.string!, state: $0["state"]!.string!, ramGB: $0["ram_gb"]!.number!)
            }
            let analysis = Analysis.local(
                s, delta: delta, topApps: c["top"]!.array!.map { ($0["app"]!.string!, $0["gb"]!.number!) },
                watched: c["watched"]!.array!.map { $0.string! }, vms: vms,
                plan: Fit(s, modelGB: a[0], overheadGB: a[1], gpuGB: a[2]))
            var actual = analysis.json
            actual["escalate"] = nil  // only Claude's replies carry these
            actual["escalate_reason"] = nil
            assertSame(actual, c["out"]!)
        }
    }

    @Test func processes() {
        let detect = Self.golden["detect"]!
        let found = LocalModels.detect(detect["in"]!.string!)
        assertSame(.array(found.map { model in
            var j = model.json
            j["pids"] = nil
            j["pid"] = .int(model.pids[0])
            return j
        }), detect["out"]!)
        assertSame(.array(LocalModels.merge(found).map(\.json)), detect["merged"]!)

        let ps = Self.golden["ps"]!
        assertSame(.object(usageByApp(ps["in"]!.string!).mapValues {
            ["rss": .double($0.bytes), "procs": .int($0.processes)]
        }), ps["out"]!)
    }

    @Test func names() {
        for c in cases("names") { #expect(appName(of: c.array![0].string!) == c.array![1].string!) }
        for c in cases("labels") { #expect(LocalModels.label(for: c.array![0].string!) == c.array![1].string!) }
        for c in cases("split") {
            assertSame(LocalModels.splitArguments(c.array![0].string!).map { JSON($0) } ?? .null, c.array![1], c.array![0].string!)
        }
    }

    @Test func settings() {
        for c in cases("settings") {
            let key = c["key"]!.string!
            do {
                let value = try Settings.clean(key, c["in"]!)
                #expect(c["out"] != nil, "\(key) should have been rejected")
                assertSame(value, c["out"] ?? .null, key)
            } catch {
                #expect(error.localizedDescription == c["error"]?.string, "\(key)")
            }
        }
        assertSame(.object(Settings.defaults), Self.golden["defaults"]!)
    }

    @Test func cost() {
        for c in cases("estimates") {
            let j = c["in"]!
            var stats = UsageStats()
            stats.api.samples = Int(j["api_samples"]!.number!)
            stats.api.input = j["api_avg_in"]!.number
            stats.api.output = j["api_avg_out"]!.number
            stats.perDay = j["per_day"]!.number
            assertSame(stats.estimates(dailyLimit: 20), c["out"]!)
        }
        assertSame(.array(ClaudeModel.all.map(\.json)), Self.golden["models"]!)
    }

    @Test func prompt() { #expect(Prompt.system == Self.golden["prompt"]!.string!) }

    @Test func jsonText() throws {
        let text = Self.golden["text"]!, value = text["value"]!
        #expect(value.serialized() == text["line"]!.string!)
        #expect(value.serialized(indent: 1) == text["indented"]!.string!)
        #expect(value.serialized(indent: 2) == text["two"]!.string!)
        try #expect(JSON.parse(text["line"]!.string!) == value)
    }
}
