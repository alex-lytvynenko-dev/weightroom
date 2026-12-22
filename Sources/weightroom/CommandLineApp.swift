import Foundation
import WeightRoomCore

/// `weightroom [flags]`: the monitor and the dashboard server, without a menu bar item.
enum CommandLineApp {
    private static let help = """
        usage: weightroom [flags] | weightroom menubar | weightroom window [url]

        Memory watcher with Claude analysis (macOS).

          --port N              port for the local server (default 8765)
          --interval S          seconds between local samples (default 10)
          --min-gap-minutes N   minimum time between automatic Claude checks (default 5; red status uses 2)
          --daily-limit N       max automatic Claude checks per 24 h (default 20); manual checks are not limited
          --model-gb N          size of the model weights you plan to load
          --overhead-gb N       KV cache/activation allowance (default from Setup)
          --no-notify           no macOS notifications
          --no-open             don't open the browser
          --once                print one sample as JSON and exit
          -h, --help            show this help
        """

    private struct Options {
        var port: UInt16 = 8765
        var interval = 10.0, modelGB = 0.0
        var minGapMinutes, dailyLimit, overheadGB: Double?
        var notify = true, open = true, once = false

        init(_ arguments: [String]) throws {
            var rest = arguments[...]
            while let argument = rest.popFirst() {
                let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
                let flag = parts.first ?? ""
                func number() throws -> Double {
                    guard let text = parts.count > 1 ? parts[1] : rest.popFirst() else { throw Failure("\(flag) needs a value") }
                    guard let value = Double(text), value.isFinite else { throw Failure("\(flag): invalid number '\(text)'") }
                    return value
                }
                func whole() throws -> Int {
                    guard let value = Int(exactly: try number()) else { throw Failure("\(flag) needs a whole number") }
                    return value
                }
                switch flag {
                case "--port":
                    guard let value = UInt16(exactly: try whole()) else { throw Failure("--port must be between 0 and 65535") }
                    port = value
                case "--interval": interval = try number()
                case "--min-gap-minutes": minGapMinutes = try number()
                case "--daily-limit": dailyLimit = Double(try whole())
                case "--model-gb": modelGB = try number()
                case "--overhead-gb": overheadGB = try number()
                case "--no-notify": notify = false
                case "--no-open": open = false
                case "--once": once = true
                case "-h", "--help":
                    print(CommandLineApp.help)
                    exit(0)
                default: throw Failure("unrecognized argument: \(argument)")
                }
            }
            guard interval > 0 else { throw Failure("--interval must be more than 0") }
        }
    }

    static func run(_ arguments: [String]) {
        do {
            try start(Options(arguments))
        } catch {
            FileHandle.standardError.write(Data("weightroom: \(error.localizedDescription)\n".utf8))
            exit(2)
        }
    }

    private static func start(_ options: Options) throws {
        Paths.loadEnvironmentFiles()
        let settings = Settings()
        settings.load()
        try settings.override(["min_gap_minutes": options.minGapMinutes, "daily_limit": options.dailyLimit,
                               "overhead_gb": options.overheadGB])
        let monitor = Monitor(settings: settings, interval: options.interval, plannedGB: options.modelGB,
                              notifies: options.notify)
        if options.once {
            print(monitor.sampleOnce().serialized(indent: 2))
            return
        }

        let server = try API.serve(monitor, port: options.port)
        monitor.start()
        server.start()
        let url = "http://127.0.0.1:\(options.port)"
        print("WeightRoom running at \(url)  (local sampling every \(options.interval.short)s; Claude is asked only when "
            + "something significant changes, \(monitor.connectionSummary))")
        if options.open { _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: [url]) }

        signal(SIGINT) { _ in
            _ = write(STDOUT_FILENO, "\nbye\n", 5)
            _exit(0)
        }
        dispatchMain()
    }
}
