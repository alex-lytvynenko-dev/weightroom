import AppKit
import WeightRoomCore

/// The menu bar item: live status at a glance, details and setup in a window.
final class MenuBarApp: NSObject, NSApplicationDelegate {
    /// Run the monitor, its local server and the menu bar item until the user quits.
    static func run(openWindow: Bool) {
        Paths.loadEnvironmentFiles()
        let settings = Settings()
        settings.load()
        let monitor = Monitor(settings: settings)
        let server: HTTPServer
        do {
            server = try API.serve(monitor, port: Launcher.port)
        } catch {
            print("WeightRoom is already running (port in use).")
            return
        }
        monitor.start()
        server.start()

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // no Dock icon
        let delegate = MenuBarApp(monitor: monitor, openWindowAtStart: openWindow)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private let monitor: Monitor
    private let openWindowAtStart: Bool
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var window: Process?
    private var shown: Content?
    private var timer: Timer?

    private init(monitor: Monitor, openWindowAtStart: Bool) {
        self.monitor = monitor
        self.openWindowAtStart = openWindowAtStart
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.title = "WeightRoom"
        item.menu = NSMenu()
        refresh()
        let timer = Timer(timeInterval: 4, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        if openWindowAtStart { openWindow() }
    }

    /// WeightRoom.app was opened again while it is running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openWindow()
        return false
    }

    // MARK: Window

    private func openWindow(_ fragment: String = "") {
        closeWindow()  // reopen on the requested page
        window = Launcher.openWindow(fragment)
    }

    private func closeWindow() {
        if let window, window.isRunning { window.terminate() }
        window = nil
    }

    // MARK: Menu

    /// What the menu currently says; compared so that an open menu is only rebuilt when something changed.
    private struct Content: Equatable {
        var status: [String]
        var steps: [String]
        var isChecking: Bool
    }

    @objc private func refresh() {
        guard let glance = monitor.glance() else { return }
        let dot = ["🟢", "🟡", "🔴"][glance.sample.status == .green ? 0 : glance.sample.status == .amber ? 1 : 2]
        // The dot alone is narrow enough for a crowded, notched menu bar.
        let memory = monitor.settings.showsFreeMemoryInMenuBar ? " \(glance.sample.availGB.fixed(1)) GB" : ""
        item.button?.title = dot + memory + (glance.isChecking ? " …" : "")

        let content = MenuBarApp.content(glance)
        if content != shown {
            shown = content
            rebuildMenu(content)
        }
    }

    private static func content(_ glance: Monitor.Glance) -> Content {
        let sample = glance.sample
        var status: [String] = []
        if let check = glance.latest {
            let analysis = check.analysis, present = sample.status.level
            // Improvements never trigger a (paid) Claude check, so the last verdict can be older and
            // worse than what the monitor sees now. Label it as earlier instead of showing it as current.
            let stale = analysis.level > present
            status.append((stale ? "Earlier (\(clock(check.t))), " : "") + "\(analysis.level.label): \(analysis.headline)")
            if stale { status.append("Now: \(present.label), \(sample.reasons.first ?? "")") }
            let trend = analysis.trend.replacingOccurrences(of: "_", with: " ")
            status.append("Trend: \(trend)  ·  checked \(clock(check.t))")
        } else {
            status.append("Local monitoring only (Claude not asked yet)")
        }
        let pressure = [1: "normal", 2: "warn", 4: "critical"][sample.pressure] ?? "\(sample.pressure)"
        status.append("Available \(sample.availGB.fixed(1)) GB  ·  swap \(sample.swapUsedGB.fixed(1)) GB  ·  \(pressure) pressure")
        for model in glance.models.prefix(3) {
            status.append("Model: \(model.name)  (\((model.weightsGB ?? model.rssGB).fixed(1)) GB)")
        }
        let steps = (glance.latest?.analysis.actions ?? []).prefix(3).enumerated().map { "\($0.offset + 1). \($0.element.title)" }
        return Content(status: status.map { String($0.prefix(90)) }, steps: steps.map { String($0.prefix(90)) },
                       isChecking: glance.isChecking)
    }

    private func rebuildMenu(_ content: Content) {
        guard let menu = item.menu else { return }
        menu.removeAllItems()
        for text in content.status { menu.addItem(withTitle: text, action: nil, keyEquivalent: "") }
        if !content.steps.isEmpty {
            menu.addItem(.separator())
            for text in content.steps { menu.addItem(withTitle: text, action: nil, keyEquivalent: "") }
        }
        menu.addItem(.separator())
        for (title, action) in [("Check now", #selector(checkNow)), ("Details…", #selector(showDetails)),
                                ("Settings…", #selector(showSettings))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit WeightRoom", action: #selector(quit), keyEquivalent: "").target = self
    }

    // MARK: Actions

    @objc private func checkNow() {
        if let block = monitor.budgetBlock() {
            let alert = NSAlert()
            alert.messageText = "Check anyway?"
            alert.informativeText = "Blocked: \(block)."
            alert.addButton(withTitle: "Run anyway")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        monitor.startCheck("manual")
        refresh()
    }

    @objc private func showDetails() { openWindow() }
    @objc private func showSettings() { openWindow("#setup") }

    @objc private func quit() {
        closeWindow()
        NSApp.terminate(nil)
    }
}
