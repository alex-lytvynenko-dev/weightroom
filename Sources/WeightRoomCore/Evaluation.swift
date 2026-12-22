import Foundation

/// The traffic light.
public enum Status: String, Comparable {
    case green, amber, red

    var rank: Int { self == .green ? 0 : self == .amber ? 1 : 2 }
    public static func < (a: Status, b: Status) -> Bool { a.rank < b.rank }

    /// The analysis level that says the same thing.
    public var level: Level { self == .green ? .ok : self == .amber ? .caution : .actNow }
}

/// Traffic-light status plus human-readable reasons.
func classify(_ s: Sample) -> (Status, [String]) {
    var red: [String] = [], amber: [String] = [], note: [String] = []
    let share = s.availGB / s.totalGB
    if s.pressure >= 4 {
        red.append("macOS reports CRITICAL memory pressure")
    } else if s.pressure == 2 {
        amber.append("macOS reports memory pressure: WARN")
    }
    if s.swapOutMBs > 10 {
        red.append("heavy swap-out: \(s.swapOutMBs.fixed(0)) MB/s")
    } else if s.swapOutMBs > 0.5 {
        amber.append("swapping out \(s.swapOutMBs.fixed(1)) MB/s")
    }
    let tight = s.availGB < 0.20 * s.totalGB
    if s.availGB < 0.08 * s.totalGB {
        red.append("only \(s.availGB.fixed(1)) GB available (\(share.percent))")
    } else if tight {
        amber.append("available memory low: \(s.availGB.fixed(1)) GB (\(share.percent))")
    }
    // macOS keeps swapped pages on disk until something touches them again, so "swap in use" stays
    // high long after a model is unloaded. It only matters while memory is tight; with plenty free
    // it is leftover from earlier and must not keep the status red.
    let swap = s.swapUsedGB.fixed(1)
    if s.swapUsedGB >= 4 && tight {
        red.append("\(swap) GB of swap in use")
    } else if s.swapUsedGB >= 1 && tight {
        amber.append("\(swap) GB of swap in use")
    } else if s.swapUsedGB >= 1 {
        note.append("\(swap) GB of swap left over from earlier (harmless while memory is free)")
    }
    if s.swapInMBs > 10 {
        amber.append("reading back from swap: \(s.swapInMBs.fixed(0)) MB/s")
    }
    if !red.isEmpty { return (.red, red + amber + note) }
    if !amber.isEmpty { return (.amber, amber + note) }
    return (.green, ["memory healthy"] + note)
}

/// Approximate memory the GPU may wire on Apple Silicon (default ~2/3, ~3/4 above 36 GB).
func gpuLimitGB(totalGB: Double, wiredLimitMB: Int = 0) -> Double {
    wiredLimitMB > 0 ? Double(wiredLimitMB) / 1024 : totalGB * (totalGB > 36 ? 0.75 : 0.667)
}

/// Can a planned model be loaded without swapping?
struct Fit {
    enum Verdict: String {
        case safe, tight
        case willSwap = "will_swap"
        case exceedsGPULimit = "exceeds_gpu_limit"
    }

    var modelGB, needGB, headroomGB, freeUpGB, gpuLimitGB: Double
    var verdict: Verdict
    var runningModelsGB: Double?  // set when local models are loaded right now

    /// Nil when no model is planned.
    init?(_ s: Sample, modelGB: Double, overheadGB: Double, gpuGB: Double) {
        guard modelGB > 0 else { return nil }
        let need = modelGB * 1.1 + overheadGB  // weights + loader slack + KV cache / activations
        let headroom = s.availGB - need
        let margin = max(1.5, 0.05 * s.totalGB)  // keep a cushion for the OS and open apps
        if need > gpuGB {
            verdict = .exceedsGPULimit
        } else if headroom >= margin {
            verdict = .safe
        } else if headroom >= 0 {
            verdict = .tight
        } else {
            verdict = .willSwap
        }
        self.modelGB = modelGB
        needGB = need.rounded(1)
        headroomGB = headroom.rounded(1)
        freeUpGB = max(0, need + margin - s.availGB).rounded(1)
        gpuLimitGB = gpuGB.rounded(1)
    }

    var json: JSON {
        var j: JSON = ["model_gb": .double(modelGB), "need_gb": .double(needGB), "headroom_gb": .double(headroomGB),
                       "free_up_gb": .double(freeUpGB), "gpu_limit_gb": .double(gpuLimitGB),
                       "verdict": .string(verdict.rawValue)]
        if let runningModelsGB {
            j["running_models_gb"] = .double(runningModelsGB)
            j["headroom_if_unloaded_gb"] = .double((headroomGB + runningModelsGB).rounded(1))
        }
        return j
    }
}
