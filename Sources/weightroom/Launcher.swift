import AppKit
import WeightRoomCore

/// Starting WeightRoom.app: make sure the menu bar app is running, then show the window.
enum Launcher {
    static let port: UInt16 = 8765
    static let url = "http://127.0.0.1:\(port)/"

    @MainActor
    static func run() {
        prepareEnvironment()
        if isServing() {
            closeWindows()
            openWindow()
        } else {
            MenuBarApp.run(openWindow: true)
        }
    }

    /// Apps started from the Finder get a bare environment and no log.
    private static func prepareEnvironment() {
        let home = NSHomeDirectory()
        setenv("PATH", "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + (Shell.env("PATH") ?? "/usr/bin:/bin:/usr/sbin:/sbin"), 1)
        setenv("USER", NSUserName(), 0)
        freopen(Paths.log.path, "a", stdout)
        freopen(Paths.log.path, "a", stderr)
        setvbuf(stdout, nil, _IOLBF, 0)
    }

    /// Whether a monitor answers on the usual port. Blocks for up to a second.
    static func isServing() -> Bool {
        guard let address = URL(string: url + "api/state") else { return false }
        var alive = false
        let done = DispatchSemaphore(value: 0)
        let request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
        URLSession.shared.dataTask(with: request) { _, response, _ in
            alive = (response as? HTTPURLResponse)?.statusCode == 200
            done.signal()
        }.resume()
        done.wait()
        return alive
    }

    /// The window is a process of its own, so it can come and go without touching the monitor.
    @discardableResult
    static func openWindow(_ fragment: String = "") -> Process? {
        spawn(["window", url + fragment])
    }

    /// Start another copy of this program.
    @discardableResult
    static func spawn(_ arguments: [String]) -> Process? {
        do {
            return try Process.run(Paths.executable, arguments: arguments)
        } catch {
            logError("could not start \(arguments[0]): \(error.localizedDescription)")
            return nil
        }
    }

    /// Close windows left open by an earlier launch.
    private static func closeWindows() {
        let pattern = NSRegularExpression.escapedPattern(for: Paths.executable.path) + " window"
        let pkill = try? Process.run(URL(fileURLWithPath: "/usr/bin/pkill"), arguments: ["-f", pattern])
        pkill?.waitUntilExit()
    }
}
