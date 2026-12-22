import Foundation

/// Samples the machine, decides when Claude is worth asking, runs the checks and keeps their history.
public final class Monitor {
    /// One row of the "top memory users" list.
    struct AppRow {
        var name: String
        var gb: Double
        var processes: Int
        var previousGB: Double?
        var watched: Bool

        /// Process names that suggest a local model runner is alive.
        private static let runnerHint = Pattern("python|llama|ollama|mlx|unsloth|lm studio|lmstudio|vllm|torch", ignoreCase: true)

        var json: JSON {
            ["name": .string(name), "gb": .double(gb), "procs": .int(processes), "prev_gb": JSON(previousGB),
             "tracked": .bool(watched), "llm": .bool(AppRow.runnerHint.matches(name))]
        }
    }

    /// Why an automatic check is being held back.
    struct Waiting {
        var reasons: [String]
        var note: String?
        var until: Double?

        var json: JSON {
            var j: JSON = ["reasons": JSON(reasons)]
            if let note { j["note"] = .string(note) }
            if let until { j["at"] = .double(until) }
            return j
        }
    }

    /// Everything the dashboard, the menu and a check read. Guarded by `lock`.
    struct State {
        var history: [Sample] = []
        var rows: [AppRow] = []
        var apps = OrderedMap<Double>()
        var vms: [VirtualMachine] = []
        var models: [RunningModel] = []
        var checks: [Check] = []
        var plannedGB = 0.0
        var runningSince: Double?
        var waiting: Waiting?

        var modelsByKey: OrderedMap<Double> { OrderedMap(models.map { ($0.key, $0.rssGB) }) }

        func snapshot(of sample: Sample) -> Snapshot {
            Snapshot(sample, apps: apps, vms: vms, modelGB: plannedGB, models: modelsByKey)
        }

        var automaticToday: Int { checks.filter { $0.trigger != "manual" && $0.t > now() - 86400 }.count }
        var manualToday: Int { checks.filter { $0.trigger == "manual" && $0.t > now() - 86400 }.count }
    }

    private static let historyLimit = 720  // 2 h at one sample every 10 s
    private static let checksInMemory = 50

    public let settings: Settings
    let claude: Claude
    private let interval: Double
    private let notifies: Bool
    private let totalBytes = Double(Sysctl.int("hw.memsize"))
    private let chip: String
    let defaultGPULimitGB: Double

    private let lock = NSLock()
    private var state = State()

    // Used only by the sampling thread.
    private var previousCounters: (t: Double, counters: MemoryCounters)?
    private var lastStatus = Status.green
    private var pending = 0
    private var modelsReadAt = 0.0
    private var vmsReadAt = 0.0
    private var openFiles: [Int: (t: Double, files: [String])] = [:]

    public init(settings: Settings, interval: Double = 10, plannedGB: Double = 0, notifies: Bool = true) {
        self.settings = settings
        self.interval = interval
        self.notifies = notifies
        claude = Claude(settings: settings)
        let brand = Sysctl.string("machdep.cpu.brand_string").trimmed
        chip = brand.isEmpty ? "unknown" : brand
        defaultGPULimitGB = gpuLimitGB(totalGB: totalBytes / bytesPerGB, wiredLimitMB: Sysctl.int("iogpu.wired_limit_mb"))
        state.plannedGB = plannedGB
        state.checks = Paths.readLines(Paths.checks, last: Monitor.checksInMemory).compactMap(Check.init)
    }

    private func locked<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    private var current: State { locked { $0 } }
    private var gpuGB: Double { settings.gpuLimitGB ?? defaultGPULimitGB }

    // MARK: - Sampling

    /// Sample forever, on a thread of its own.
    public func start() {
        Thread.detachNewThread { [self] in
            while true {
                autoreleasepool { tick() }
                Thread.sleep(forTimeInterval: interval)
            }
        }
    }

    private func tick() {
        guard let sample = readSample() else {
            logError("sample failed: no memory statistics")
            return
        }
        refreshApps()
        refreshVMs()
        refreshModels()
        locked {
            $0.history.append(sample)
            if $0.history.count > Monitor.historyLimit { $0.history.removeFirst() }
        }
        react(to: sample)
    }

    private func readSample() -> Sample? {
        guard let counters = MemoryCounters.read() else { return nil }
        let t = now()
        defer { previousCounters = (t, counters) }
        return Sample(counters, totalBytes: totalBytes, at: t, previous: previousCounters)
    }

    private func refreshApps() {
        let usage = usageByApp(Shell.output([Tool.ps, "-axo", "pid=,rss=,comm="])).pairs
        let watched = Set(settings.watchedApps)
        locked { state in
            let previous = state.checks.last?.snapshot.apps
            let rows = usage.sortedDescending { $0.value.gb }.map {
                AppRow(name: $0.key, gb: $0.value.gb, processes: $0.value.processes, previousGB: previous?[$0.key],
                       watched: watched.contains($0.key))
            }
            state.apps = OrderedMap(usage.filter { $0.value.gb >= 0.05 }.map { ($0.key, $0.value.gb) })
            state.rows = Array(rows.prefix(12)) + rows.dropFirst(12).filter(\.watched)  // watched apps always stay visible
        }
    }

    private func refreshVMs() {
        guard now() - vmsReadAt >= 60 else { return }
        vmsReadAt = now()
        let list = try? JSON.parse(Shell.output([Tool.prlctl, "list", "-a", "-i", "--json"], timeout: 10))
        let vms = (list?.array ?? []).map { vm -> VirtualMachine in
            let size = vm["Hardware"]?["memory"]?["size"]?.text ?? "0"  // "8192Mb"
            let mb = Double(size.filter(\.isNumber)) ?? 0
            return VirtualMachine(name: vm["Name"]?.text ?? "unknown", state: vm["State"]?.text ?? "unknown",
                                  ramGB: (mb / 1024).rounded(1))
        }
        locked { $0.vms = vms }
    }

    /// Which local models are running right now (every ~20 s; cheap, local only).
    private func refreshModels() {
        guard now() - modelsReadAt >= 20 else { return }
        modelsReadAt = now()
        var processes = LocalModels.detect(Shell.output([Tool.ps, "-axo", "pid=,rss=,command="]))
        // No model on the command line: look at the weight files the largest ones have open.
        let unnamed = processes.indices.filter { processes[$0].model == nil }
            .sortedDescending { processes[$0].rssGB }.prefix(3)
        for i in unnamed where processes[i].rssGB >= 1 {
            let files = weightFiles(openIn: processes[i].pids[0])
            guard let first = files.first else { continue }
            let total = files.compactMap(LocalModels.weightsGB).reduce(0, +)
            processes[i].model = LocalModels.label(for: first)
            processes[i].weightsGB = total > 0 ? total : nil
            processes[i].source = "open files"
        }
        let models = LocalModels.merge(processes) + LocalModels.fromLocalAPIs()
        locked { $0.models = models }
    }

    private func weightFiles(openIn pid: Int) -> [String] {
        openFiles = openFiles.filter { now() - $0.value.t < 120 }
        if let known = openFiles[pid] { return known.files }
        let files = LocalModels.openWeightFiles(pid: pid)
        openFiles[pid] = (now(), files)
        return files
    }

    /// Two readings a second apart, for `--once`.
    public func sampleOnce() -> JSON {
        _ = readSample()
        Thread.sleep(forTimeInterval: 1)
        let sample = readSample()
        refreshApps()
        return ["sample": sample?.json ?? .null, "top": .array(current.rows.prefix(8).map(\.json))]
    }

    // MARK: - Deciding when to ask

    /// Decide, locally and for free, whether the situation justifies a Claude request.
    private func react(to sample: Sample) {
        if sample.status != lastStatus, sample.status != .green {
            logInfo("\(clock(now(), seconds: true)) \(lastStatus.rawValue) -> \(sample.status.rawValue): "
                + sample.reasons.joined(separator: "; "))
        }
        lastStatus = sample.status

        let state = current
        guard state.runningSince == nil, state.history.count >= 2, claude.isAvailable else { return }
        let last = state.checks.last
        let reasons: [String]
        if let last {
            reasons = autoTriggers(Delta(from: last.snapshot, to: state.snapshot(of: sample)), settings.sensitivity)
        } else {  // first check ever: only worth it if there is something to talk about
            reasons = (sample.status == .green ? [] : ["memory is not healthy"])
                + (state.models.isEmpty ? [] : ["a local model is running"])
        }
        guard !reasons.isEmpty else {
            pending = 0
            locked { $0.waiting = nil }
            return
        }

        pending += 1
        let gap = sample.status == .red ? 120 : settings.minGapMinutes * 60  // react faster when swapping hard
        let due = last.map { $0.t + gap } ?? 0
        var waiting: Waiting?
        if let block = claude.budgetBlock() {
            waiting = Waiting(reasons: reasons, note: block)
        } else if state.automaticToday >= settings.dailyLimit {
            waiting = Waiting(reasons: reasons, note: "daily limit of \(settings.dailyLimit) automatic checks reached")
        } else if pending >= 2, now() >= due {  // must persist for two samples: ignore blips
            pending = 0
            startCheck(last == nil ? "start" : "change")
        } else {
            waiting = Waiting(reasons: reasons, until: max(due, now() + interval))
        }
        locked { $0.waiting = waiting }
    }

    // MARK: - Checks

    /// Why a check would exceed the monthly budget, or nil.
    public func budgetBlock() -> String? { claude.budgetBlock() }

    /// Start a check in the background. False if one is already running or not allowed.
    @discardableResult
    public func startCheck(_ trigger: String) -> Bool {
        if trigger != "manual", claude.budgetBlock() != nil { return false }
        let started = locked { state -> Bool in
            guard state.runningSince == nil, !state.history.isEmpty else { return false }
            state.runningSince = now()
            return true
        }
        if started { Thread.detachNewThread { [self] in autoreleasepool { runCheck(trigger) } } }
        return started
    }

    private func runCheck(_ trigger: String) {
        defer { locked { $0.runningSince = nil } }
        let state = current
        guard let sample = state.history.last else { return }
        let snapshot = state.snapshot(of: sample)
        let previous = state.checks.last
        let delta = previous.map { Delta(from: $0.snapshot, to: snapshot) }
        let plan = fit(state, sample)

        var analysis: Analysis
        var model = claude.model(for: trigger)
        var source = "claude", error: String?, usage = JSON.null, escalatedFrom = JSON.null
        do {
            let context = self.context(state, sample, delta: delta, plan: plan)
            let first = try claude.ask(context, model: model)
            Ledger.record(first.usage, trigger: trigger)  // paid for even if the reply is malformed
            usage = first.usage.json
            analysis = try Analysis(reply: first.text)
            if claude.shouldEscalate(trigger: trigger, usedModel: model, analysis: analysis) {
                do {
                    let stronger = claude.model(for: "manual")
                    let second = try claude.ask(context, model: stronger)
                    Ledger.record(second.usage, trigger: trigger, escalated: true)
                    let better = try Analysis(reply: second.text)
                    escalatedFrom = ["model": .string(model), "reason": .string(analysis.escalateReason),
                                     "headline": .string(analysis.headline)]
                    (analysis, model, usage) = (better, stronger, second.usage.json)
                } catch {  // keep the first model's answer
                    logError("escalation failed: \(error.localizedDescription)")
                }
            }
        } catch let failure {
            source = "local"
            error = failure.localizedDescription
            logError("Claude check failed: \(failure.localizedDescription)")
            analysis = .local(sample, delta: delta, topApps: state.rows.prefix(8).map { ($0.name, $0.gb.rounded(2)) },
                              watched: settings.watchedApps, vms: state.vms, plan: plan)
        }

        let check = Check(t: now(), trigger: trigger, source: source, error: error, usage: usage, model: model,
                          escalatedFrom: escalatedFrom, snapshot: snapshot, delta: delta, analysis: analysis,
                          modelGB: state.plannedGB)
        locked { $0.checks = Array(($0.checks + [check]).suffix(Monitor.checksInMemory)) }
        Paths.append(check.json.serialized(), to: Paths.checks)

        let worse = previous.map { analysis.level > $0.analysis.level } ?? false
        if notifies, trigger != "manual", worse || analysis.level == .actNow,
           Notifications.allowed(analysis.level, settings: settings) {
            let what = analysis.level == .caution ? "getting tight" : analysis.level == .actNow ? "act now" : "update"
            Notifications.show("WeightRoom: \(what)", analysis.headline)
        }
    }

    /// Everything Claude is told. Review this when adding data: no command lines, tab titles or file names.
    private func context(_ state: State, _ s: Sample, delta: Delta?, plan: Fit?) -> JSON {
        let window = state.history.filter { $0.t >= s.t - 600 }
        func r2(_ value: Double) -> JSON { .double(value.rounded(2)) }

        let present: JSON = [
            "used_gb": r2(s.usedGB), "app_gb": r2(s.appGB), "wired_gb": r2(s.wiredGB), "compressed_gb": r2(s.compressedGB),
            "cache_gb": r2(s.cacheGB), "avail_gb": r2(s.availGB), "swap_used_gb": r2(s.swapUsedGB),
            "swapout_mbs": r2(s.swapOutMBs), "swapin_mbs": r2(s.swapInMBs),
            "pressure_level(1=normal,2=warn,4=critical)": .int(s.pressure), "status": .string(s.status.rawValue),
            "reasons": JSON(s.reasons),
        ]
        let trend: JSON = [
            "min_avail_gb": r2(window.map(\.availGB).min() ?? s.availGB),
            "max_swap_used_gb": r2(window.map(\.swapUsedGB).max() ?? s.swapUsedGB),
            "max_swapout_mbs": .double((window.map(\.swapOutMBs).max() ?? s.swapOutMBs).rounded(1)),
            "avail_trend_gb": r2(s.availGB - (window.first?.availGB ?? s.availGB)),
        ]
        let models = state.models.map { model -> JSON in
            var j: JSON = ["runner": .string(model.runner)]
            if let name = model.model { j["model"] = .string(name) }
            if let weights = model.weightsGB { j["weights_gb"] = .double(weights) }
            j["rss_gb"] = .double(model.rssGB)
            if let stop = model.stop { j["stop"] = .string(stop) }
            return j
        }
        let previous = state.checks.last.map { check -> JSON in
            ["minutes_ago": .double(((now() - check.t) / 60).rounded(1)), "level": .string(check.analysis.level.rawValue),
             "headline": .string(check.analysis.headline), "actions_it_suggested": JSON(check.analysis.actions.map(\.title))]
        }
        return [
            "machine": ["chip": .string(chip), "ram_gb": .double(s.totalGB.rounded(1)),
                        "approx_gpu_wired_limit_gb": .double(gpuGB.rounded(1))],
            "now": present,
            "last_10_min": trend,
            "top_apps_rss_gb": .array(state.rows.prefix(8).map {
                ["app": .string($0.name), "gb": r2($0.gb), "procs": .int($0.processes)]
            }),
            "parallels_vms": .array(state.vms.map(\.json)),
            "local_models_running": .array(models),
            "planned_model": plan?.json ?? .null,
            "previous_check": previous ?? .null,
            "since_previous_check": delta?.json ?? .null,
        ]
    }

    // MARK: - For the dashboard and the menu

    private func fit(_ state: State, _ sample: Sample) -> Fit? {
        var fit = Fit(sample, modelGB: state.plannedGB, overheadGB: settings.overheadGB, gpuGB: gpuGB)
        if !state.models.isEmpty { fit?.runningModelsGB = state.models.reduce(0) { $0 + $1.rssGB }.rounded(1) }
        return fit
    }

    /// Set the planned model size; returns its fit.
    func plan(_ gb: Double) -> JSON {
        let state = locked { state -> State in
            state.plannedGB = gb
            return state
        }
        return state.history.last.flatMap { fit(state, $0)?.json } ?? .null
    }

    var runningSince: Double? { locked { $0.runningSince } }

    func clearHistory() {
        locked { $0.checks = [] }
        try? FileManager.default.removeItem(at: Paths.checks)
    }

    /// What the menu bar item needs.
    public struct Glance {
        public let sample: Sample
        public let latest: Check?
        public let models: [RunningModel]
        public let isChecking: Bool
    }

    /// Nil until the first sample has been taken.
    public func glance() -> Glance? {
        let state = current
        return state.history.last.map {
            Glance(sample: $0, latest: state.checks.last, models: state.models, isChecking: state.runningSince != nil)
        }
    }

    /// Everything the dashboard shows.
    func dashboard() -> JSON {
        let state = current
        let sample = state.history.last
        let backend = claude.backend
        let automatic = claude.model(for: "auto"), manual = claude.model(for: "manual")
        let history = state.history.map { h -> JSON in
            [.int(Int(h.t.rounded(.toNearestOrEven))), .double(h.availGB.rounded(2)), .double(h.swapUsedGB.rounded(2)),
             .double(h.swapOutMBs.rounded(1)), .string(h.status.rawValue)]
        }
        var liveDelta = JSON.null
        if let sample, let last = state.checks.last {
            liveDelta = Delta(from: last.snapshot, to: state.snapshot(of: sample)).json
        }
        let ai: JSON = [
            "available": .bool(claude.isAvailable), "backend": .string(backend.rawValue),
            "model": .string(automatic), "model_label": .string(ClaudeModel.label(automatic)),
            "manual_model": .string(manual), "manual_model_label": .string(ClaudeModel.label(manual)),
        ]
        let usage: JSON = [
            "auto_today": .int(state.automaticToday), "daily_limit": .int(settings.dailyLimit),
            "manual_today": .int(state.manualToday),
            "min_gap_minutes": .int(Int(settings.minGapMinutes.rounded(.toNearestOrEven))),
            "month_spend": backend == .api ? .double(Ledger.monthSpend().rounded(4)) : .null,
            "monthly_cap": backend == .api ? .double(settings.monthlyCapUSD) : .null,
        ]
        return [
            "now": sample?.json ?? .null, "history": .array(history),
            "groups": .array(state.rows.map(\.json)), "vms": .array(state.vms.map(\.json)), "chip": .string(chip),
            "fit": sample.flatMap { fit(state, $0)?.json } ?? .null, "models": .array(state.models.map(\.json)),
            "model_gb": .double(state.plannedGB), "interval": .double(interval), "ai": ai,
            "latest": state.checks.last?.json ?? .null, "timeline": .array(state.checks.suffix(15).map(\.brief)),
            "running_since": JSON(state.runningSince), "waiting": state.waiting?.json ?? .null,
            "live_delta": liveDelta, "usage": usage,
        ]
    }

    /// One line for the terminal: where Claude's advice comes from.
    public var connectionSummary: String {
        let models = ["auto", "manual"].map { ClaudeModel.label(claude.model(for: $0)) }
        return "max \(settings.dailyLimit)/day, via \(claude.backend.rawValue) (\(models[0]), Check now \(models[1]))"
            + (claude.isAvailable ? "" : " - OFF: configure it in Setup")
    }
}
