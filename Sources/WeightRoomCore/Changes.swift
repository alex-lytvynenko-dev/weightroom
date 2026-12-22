import Foundation

struct VirtualMachine: Equatable {
    var name: String
    var state: String
    var ramGB: Double

    var json: JSON { ["name": .string(name), "state": .string(state), "ram_gb": .double(ramGB)] }
}

/// Compact picture of the machine at one check, used to compare with the next.
struct Snapshot {
    var t: Double
    var status: Status
    var availGB, usedGB, swapUsedGB, swapOutMBs: Double
    var pressure: Int
    var apps: OrderedMap<Double>
    var vms: OrderedMap<String>
    var modelGB: Double
    var models: OrderedMap<Double>

    init(_ s: Sample, apps: OrderedMap<Double>, vms: [VirtualMachine], modelGB: Double, models: OrderedMap<Double>) {
        t = s.t
        status = s.status
        availGB = s.availGB.rounded(2)
        usedGB = s.usedGB.rounded(2)
        swapUsedGB = s.swapUsedGB.rounded(2)
        swapOutMBs = s.swapOutMBs.rounded(1)
        pressure = s.pressure
        self.apps = apps.mapValues { $0.rounded(2) }
        self.vms = OrderedMap(vms.map { ($0.name, $0.state) })
        self.modelGB = modelGB
        self.models = models
    }

    init?(_ j: JSON) {
        guard let t = j["t"]?.number, let status = j["status"]?.string.flatMap(Status.init),
              let avail = j["avail_gb"]?.number, let swap = j["swap_used_gb"]?.number,
              let apps = j["apps"]?.object, let vms = j["vms"]?.object else { return nil }
        self.t = t
        self.status = status
        availGB = avail
        usedGB = j["used_gb"]?.number ?? 0
        swapUsedGB = swap
        swapOutMBs = j["swapout_mbs"]?.number ?? 0
        pressure = Int(j["pressure"]?.number ?? 1)
        self.apps = apps.mapValues { $0.number ?? 0 }
        self.vms = vms.mapValues { $0.string ?? "" }
        modelGB = j["model_gb"]?.number ?? 0
        models = (j["models"]?.object ?? OrderedMap()).mapValues { $0.number ?? 0 }
    }

    var json: JSON {
        ["t": .double(t), "status": .string(status.rawValue), "avail_gb": .double(availGB), "used_gb": .double(usedGB),
         "swap_used_gb": .double(swapUsedGB), "swapout_mbs": .double(swapOutMBs), "pressure": .int(pressure),
         "apps": JSON(apps), "vms": JSON(vms), "model_gb": .double(modelGB), "models": JSON(models)]
    }
}

/// What changed between two checks.
struct Delta {
    struct App {
        var name: String
        var fromGB, toGB, deltaGB: Double
    }

    struct VM {
        var name: String
        var from: String?
        var to: String
    }

    var modelsStarted, modelsStopped: [String]
    var minutes: Double
    var status: (from: Status, to: Status)
    var availGB, swapUsedGB: Double
    var pressure: (from: Int, to: Int)
    var apps: [App]  // the eight biggest changes
    var vms: [VM]
    var plannedGB: (from: Double, to: Double)
    var significant: Bool

    init(from a: Snapshot, to b: Snapshot) {
        let names = a.apps.keys + b.apps.keys.filter { a.apps[$0] == nil }
        let changed = names.compactMap { name -> App? in
            let (from, to) = (a.apps[name] ?? 0, b.apps[name] ?? 0)
            return abs(to - from) >= 0.3 ? App(name: name, fromGB: from, toGB: to, deltaGB: (to - from).rounded(2)) : nil
        }
        apps = Array(changed.sortedDescending { abs($0.deltaGB) }.prefix(8))
        vms = b.vms.pairs.filter { a.vms[$0.key] != $0.value }.map { VM(name: $0.key, from: a.vms[$0.key], to: $0.value) }
        modelsStarted = b.models.keys.filter { a.models[$0] == nil }.sorted()
        modelsStopped = a.models.keys.filter { b.models[$0] == nil }.sorted()
        minutes = ((b.t - a.t) / 60).rounded(1)
        status = (a.status, b.status)
        availGB = (b.availGB - a.availGB).rounded(2)
        swapUsedGB = (b.swapUsedGB - a.swapUsedGB).rounded(2)
        pressure = (a.pressure, b.pressure)
        plannedGB = (a.modelGB, b.modelGB)
        significant = a.status != b.status || abs(availGB) >= 1.0 || abs(swapUsedGB) >= 0.25
            || a.pressure != b.pressure || !apps.isEmpty || !vms.isEmpty
            || !modelsStarted.isEmpty || !modelsStopped.isEmpty || a.modelGB != b.modelGB
    }

    var json: JSON {
        ["models_started": JSON(modelsStarted), "models_stopped": JSON(modelsStopped),
         "minutes_since_previous": .double(minutes),
         "status": [.string(status.from.rawValue), .string(status.to.rawValue)],
         "avail_gb_delta": .double(availGB), "swap_used_gb_delta": .double(swapUsedGB),
         "pressure": [.int(pressure.from), .int(pressure.to)],
         "apps_changed": .array(apps.map {
             ["app": .string($0.name), "from_gb": .double($0.fromGB), "to_gb": .double($0.toGB), "delta_gb": .double($0.deltaGB)]
         }),
         "vms_changed": .array(vms.map { ["vm": .string($0.name), "from": JSON($0.from), "to": .string($0.to)] }),
         "planned_model_gb": [.double(plannedGB.from), .double(plannedGB.to)],
         "significant": .bool(significant)]
    }
}

/// How large a worsening must be before Claude is asked.
enum Sensitivity: String, CaseIterable {
    case calm, normal, eager

    /// Drop in available memory, growth of swap, growth of a single app (GB).
    var thresholds: (availDrop: Double, swapGrowth: Double, appGrowth: Double) {
        switch self {
        case .calm: return (3.0, 1.0, 1.5)
        case .normal: return (2.0, 0.5, 1.0)
        case .eager: return (1.0, 0.25, 0.5)
        }
    }
}

/// Reasons that justify spending a Claude request. Deliberately strict: only things getting WORSE
/// (or a local model starting/stopping). Improvements are shown live without calling Claude.
func autoTriggers(_ d: Delta, _ sensitivity: Sensitivity = .normal) -> [String] {
    let limits = sensitivity.thresholds
    var why: [String] = []
    if d.status.to > d.status.from {
        why.append("status went \(d.status.from.rawValue) -> \(d.status.to.rawValue)")
    }
    if d.availGB <= -limits.availDrop { why.append("available memory fell \(abs(d.availGB).fixed(1)) GB") }
    if d.swapUsedGB >= limits.swapGrowth { why.append("swap grew \(d.swapUsedGB.fixed(1)) GB") }
    if d.pressure.to > d.pressure.from { why.append("memory pressure rose") }
    why += d.apps.filter { $0.deltaGB >= limits.appGrowth }.prefix(2).map { "\($0.name) grew \($0.deltaGB.fixed(1)) GB" }
    why += d.modelsStarted.map { "local model started: \($0)" }
    why += d.modelsStopped.map { "local model stopped: \($0)" }
    why += d.vms.filter { $0.to == "running" }.map { "VM \($0.name) is running" }
    return why
}
