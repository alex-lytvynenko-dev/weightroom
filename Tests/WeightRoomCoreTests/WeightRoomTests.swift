import Foundation
import Testing
@testable import WeightRoomCore

struct MemoryTests {
    private let page = 16384.0

    private func counters(swapOuts: Double = 0) -> MemoryCounters {
        MemoryCounters(pageSize: page, anonymous: 400_000, purgeable: 10_000, wired: 144_345, compressor: 50_000,
                       fileBacked: 200_000, swapIns: 0, swapOuts: swapOuts, swapTotal: 2 * bytesPerGB,
                       swapUsed: 1.5 * bytesPerGB, pressure: 1)
    }

    @Test func sampleArithmetic() {
        let s = Sample(counters(), totalBytes: 24 * bytesPerGB, at: 100, previous: nil)
        #expect(s.appGB == 390_000 * page / bytesPerGB)
        #expect(abs(s.usedGB - (s.appGB + s.wiredGB + s.compressedGB)) <= 1e-9)
        #expect(abs(s.availGB - (24 - s.usedGB)) <= 1e-9)
        #expect(s.swapUsedGB == 1.5)
        #expect(s.swapOutMBs == 0)  // no rate from a single reading
    }

    @Test func swapRateComesFromTwoReadings() {
        let s = Sample(counters(swapOuts: 11_200), totalBytes: 24 * bytesPerGB, at: 110, previous: (100, counters(swapOuts: 1200)))
        #expect(abs(s.swapOutMBs - (10_000 * page / 10 / 1e6)) <= 1e-9)
    }

    @Test func readsThisMac() throws {
        let c = try #require(MemoryCounters.read())
        #expect(c.pageSize * c.wired > 0)
        #expect(Sysctl.int("hw.memsize") > 1 << 30)
        #expect(!Sysctl.string("machdep.cpu.brand_string").isEmpty)
        #expect(Sysctl.int("no.such.name") == 0)
    }
}

struct LocalModelTests {
    @Test func secretsNeverLeakIntoModelNames() {
        let ps = " 10 8000000 /opt/homebrew/bin/llama-server -m /nonexistent/Q.gguf --port 8080 --api-key sk-secret\n"
        #expect(!JSON.array(LocalModels.detect(ps).map(\.json)).serialized().contains("sk-secret"))
    }

    @Test func weightsOnDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shard = folder.appendingPathComponent("model.safetensors"), link = folder.appendingPathComponent("link.gguf")
        try Data(count: 1 << 20).write(to: shard)
        try Data(count: 1 << 20).write(to: folder.appendingPathComponent("notes.txt"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: shard)
        #expect(LocalModels.weightsGB(at: folder.path) == 2.0 / 1024)  // links count, other files do not
        #expect(LocalModels.label(for: shard.path) == folder.lastPathComponent)
        #expect(LocalModels.weightsGB(at: "/nonexistent") == nil)
    }

    @Test func ollama() {
        let model = LocalModels.ollamaModel(["name": "qwen3:8b", "size": 5_368_709_120])
        #expect(model.weightsGB == 5)
        #expect(model.stop == "ollama stop qwen3:8b")
    }
}

struct ClaudeTests {
    private func claude(_ changes: [(String, JSON)] = []) throws -> Claude {
        let settings = Settings()
        try settings.setForTesting([("backend", "cli")] + changes)
        return Claude(settings: settings)
    }

    @Test func modelPerTriggerAndHandOver() throws {
        let hard = Analysis(cleaning: ["escalate": true, "escalate_reason": "VM vs model trade-off"])
        let easy = Analysis(cleaning: ["escalate": "yes"])  // only a real true counts
        let haiku = "claude-haiku-5-5", sonnet = "claude-sonnet-5-5"
        let c = try claude()
        #expect(c.model(for: "change") == haiku)
        #expect(c.model(for: "manual") == sonnet)
        #expect(c.shouldEscalate(trigger: "change", usedModel: haiku, analysis: hard))
        #expect(!c.shouldEscalate(trigger: "change", usedModel: haiku, analysis: easy))
        #expect(!c.shouldEscalate(trigger: "manual", usedModel: sonnet, analysis: hard))
        try #expect(!claude([("escalate_auto", false)]).shouldEscalate(trigger: "change", usedModel: haiku, analysis: hard))
        try #expect(!claude([("model_manual", .string(haiku))]).shouldEscalate(trigger: "change", usedModel: haiku, analysis: hard))
    }

    @Test func commandOutput() throws {
        func parse(_ stdout: String, status: Int32 = 0) throws -> (text: String, usage: TokenUsage) {
            try Claude.parseCommandOutput(.init(status: status, stdout: stdout, stderr: "", timedOut: false), model: "m")
        }
        let ok = try parse(#"{"result":"{}","usage":{"input_tokens":5,"cache_read_input_tokens":7,"output_tokens":3},"total_cost_usd":0.01}"#)
        #expect(ok.text == "{}")
        #expect(ok.usage.input == 12)
        #expect(ok.usage.output == 3)
        let loggedOut = #expect(throws: Failure.self) {
            try parse(#"{"result":"Not logged in · Please run /login","is_error":true}"#, status: 1)
        }
        #expect(loggedOut?.localizedDescription.contains("not logged in") == true)
        let failed = #expect(throws: Failure.self) { try parse("", status: 3) }
        #expect(failed?.localizedDescription == "claude CLI failed: 3")
        #expect(throws: Failure.self) { try parse(#"{"result":"  "}"#) }
    }

    @Test func keyFormatIsCheckedBeforeTheKeychain() {
        #expect(throws: Failure.self) { try Keychain().save(#"sk-ant-x"; rm -rf ~"#) }
        #expect(throws: Failure.self) { try Keychain().save("sk-ant-aaaaaaaaaaaaaaaaaaaaaaaa\n") }
    }

    @Test func quietHours() throws {
        let settings = Settings()
        func allowed(_ level: Level, _ time: String) -> Bool { Notifications.allowed(level, settings: settings, at: time) }
        #expect(allowed(.caution, "23:00"))
        try settings.setForTesting([("quiet_start", "22:30"), ("quiet_end", "07:00")])
        #expect(!allowed(.actNow, "23:00"))
        #expect(!allowed(.actNow, "06:59"))
        #expect(allowed(.actNow, "07:00"))
        try settings.setForTesting([("notify_level", "act_now")])
        #expect(!allowed(.caution, "12:00"))
        try settings.setForTesting([("notify_level", "off")])
        #expect(!allowed(.actNow, "12:00"))
    }
}

struct APITests {
    private let api = API(monitor: Monitor(settings: Settings(), notifies: false), port: 8765)

    private func request(_ method: String, _ path: String, host: String = "127.0.0.1:8765", header: String? = "1",
                         body: String = "") -> (status: Int, body: JSON?) {
        var headers = ["host": host]
        headers["x-weightroom"] = header
        let reply = api.respond(to: HTTPRequest(method: method, path: path, headers: headers, body: Data(body.utf8)))
        return (reply.status, try? JSON.parse(reply.body))
    }

    @Test func onlyLocalPagesMayAsk() {
        #expect(request("GET", "/nope", host: "evil.example").body == ["error": "bad host"])
        #expect(request("POST", "/api/model", header: nil).body == ["error": "missing header"])
        #expect(request("GET", "/nope").status == 404)
    }

    @Test func plannedModel() {
        #expect(request("POST", "/api/model", body: #"{"gb": 900}"#).body == ["ok": true, "fit": .null, "model_gb": 512.0])
        #expect(request("POST", "/api/model", body: #"{"gb": "x"}"#).status == 400)
        #expect(request("POST", "/api/model", body: "{").body == ["error": "bad json"])
    }

    @Test func servesOverTheNetwork() throws {
        let server = try HTTPServer(port: 0) { .json(["path": .string($0.path), "body": .string(String(decoding: $0.body, as: UTF8.self))]) }
        server.start()
        var ask = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/a?b=c")))
        ask.httpMethod = "POST"
        ask.httpBody = Data(repeating: UInt8(ascii: "x"), count: 40_000)
        let reply = try HTTP.send(ask)
        let json = try JSON.parse(reply.body)
        #expect(reply.status == 200)
        #expect(json["path"] == "/a")
        #expect(json["body"]?.string?.count == 40_000)
        #expect(throws: Failure.self) { try HTTPServer(port: server.port) { _ in .error("", status: 404) } }  // taken
    }
}

struct ShellTests {
    @Test func outputInputAndTimeout() throws {
        #expect(Shell.output(["/bin/echo", "hi"]) == "hi\n")
        #expect(Shell.output(["/nonexistent"]) == "")
        let big = String(repeating: "x", count: 300_000)
        try #expect(Shell.run(["/bin/cat"], input: big, timeout: 10).stdout.count == big.count)
        let start = now()
        try #expect(Shell.run(["/bin/sleep", "20"], timeout: 0.3).timedOut)
        #expect(now() - start < 5)
    }
}
