import Darwin
import Foundation

/// Raw memory counters as the kernel reports them.
struct MemoryCounters {
    var pageSize: Double
    var anonymous, purgeable, wired, compressor, fileBacked: Double  // pages
    var swapIns, swapOuts: Double  // pages since boot
    var swapTotal, swapUsed: Double  // bytes
    var pressure: Int

    static func read() -> MemoryCounters? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }

        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let hasSwap = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
        let level = Sysctl.int("kern.memorystatus_vm_pressure_level")
        return MemoryCounters(
            pageSize: Double(vm_kernel_page_size),
            anonymous: Double(stats.internal_page_count), purgeable: Double(stats.purgeable_count),
            wired: Double(stats.wire_count), compressor: Double(stats.compressor_page_count),
            fileBacked: Double(stats.external_page_count),
            swapIns: Double(stats.swapins), swapOuts: Double(stats.swapouts),
            swapTotal: hasSwap ? Double(swap.xsu_total) : 0, swapUsed: hasSwap ? Double(swap.xsu_used) : 0,
            pressure: level == 0 ? 1 : level)
    }
}

enum Sysctl {
    /// An integer value, or 0 when the name does not exist on this Mac.
    static func int(_ name: String) -> Int {
        var value: Int64 = 0  // 32-bit values fill the low half on little-endian Macs
        var size = MemoryLayout<Int64>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : 0
    }

    static func string(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer)
    }
}

/// One reading of the machine's memory, in GB and MB/s.
public struct Sample {
    public var t = 0.0
    public var totalGB = 0.0, usedGB = 0.0, appGB = 0.0, wiredGB = 0.0, compressedGB = 0.0, cacheGB = 0.0
    public var availGB = 0.0
    public var swapUsedGB = 0.0, swapTotalGB = 0.0
    public var swapOutMBs = 0.0, swapInMBs = 0.0
    public var pressure = 1
    public var status = Status.green
    public var reasons: [String] = []

    init() {}

    /// `previous` gives the swap rates: counters and the time they were read.
    init(_ c: MemoryCounters, totalBytes: Double, at time: Double, previous: (t: Double, counters: MemoryCounters)?) {
        let app = max(c.anonymous - c.purgeable, 0) * c.pageSize
        let wired = c.wired * c.pageSize
        let compressed = c.compressor * c.pageSize
        let used = app + wired + compressed
        t = time
        totalGB = totalBytes / bytesPerGB
        usedGB = used / bytesPerGB
        appGB = app / bytesPerGB
        wiredGB = wired / bytesPerGB
        compressedGB = compressed / bytesPerGB
        cacheGB = c.fileBacked * c.pageSize / bytesPerGB
        availGB = max(totalBytes - used, 0) / bytesPerGB
        swapUsedGB = c.swapUsed / bytesPerGB
        swapTotalGB = c.swapTotal / bytesPerGB
        if let previous {
            let seconds = max(time - previous.t, 0.001)
            swapOutMBs = max(c.swapOuts - previous.counters.swapOuts, 0) * c.pageSize / seconds / 1e6
            swapInMBs = max(c.swapIns - previous.counters.swapIns, 0) * c.pageSize / seconds / 1e6
        }
        pressure = c.pressure
        (status, reasons) = classify(self)
    }

    public var json: JSON {
        ["t": .double(t), "total_gb": .double(totalGB), "used_gb": .double(usedGB), "app_gb": .double(appGB),
         "wired_gb": .double(wiredGB), "compressed_gb": .double(compressedGB), "cache_gb": .double(cacheGB),
         "avail_gb": .double(availGB), "swap_used_gb": .double(swapUsedGB), "swap_total_gb": .double(swapTotalGB),
         "swapout_mbs": .double(swapOutMBs), "swapin_mbs": .double(swapInMBs), "pressure": .int(pressure),
         "status": .string(status.rawValue), "reasons": JSON(reasons)]
    }
}

// MARK: - Applications

struct AppUsage: Equatable {
    var bytes = 0.0
    var processes = 0
    var gb: Double { bytes / bytesPerGB }
}

private let appInPath = Pattern(#"/([^/]+)\.app(?:/|$)"#)
private let psLine = Pattern(#"^\s*(\d+)\s+(\d+)\s+(.+)$"#)

/// Collapse a process path into the app it belongs to (helpers -> parent app).
func appName(of command: String) -> String {
    if let match = appInPath.groups(in: command) { return match[1] }
    let name = command.trimmed.baseName
    return name.isEmpty ? command : name
}

/// Split `ps -axo pid=,rss=,<text>=` output into its columns. RSS arrives in KB.
func parsePS(_ text: String) -> [(pid: Int, bytes: Double, command: String)] {
    text.lines.compactMap { line in
        guard let g = psLine.groups(in: String(line)), let pid = Int(g[1]), let kb = Double(g[2]) else { return nil }
        return (pid, kb * 1024, g[3])
    }
}

/// Resident memory per application.
func usageByApp(_ ps: String) -> OrderedMap<AppUsage> {
    var apps = OrderedMap<AppUsage>()
    for process in parsePS(ps) {
        let name = appName(of: process.command)
        var usage = apps[name] ?? AppUsage()
        usage.bytes += process.bytes
        usage.processes += 1
        apps[name] = usage
    }
    return apps
}
