import AppKit
import WebKit
import WeightRoomCore

/// The dashboard in a native window. The window closes when another app comes to the front. That ends this
/// process and the WebKit processes behind the page, which frees their memory; the monitor keeps running.
final class WindowApp: NSObject, NSApplicationDelegate, WKUIDelegate, WKNavigationDelegate {
    static func run(url: String) {
        guard let url = URL(string: url) else {
            logError("not a web address: \(url)")
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = WindowApp(url: url)
        app.delegate = delegate
        app.mainMenu = delegate.menu()
        withExtendedLifetime(delegate) { app.run() }
    }

    private let url: URL
    private var window: NSWindow?
    private let page = WKWebView()

    private init(url: URL) { self.url = url }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "WeightRoom"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 780, height: 600)
        window.contentView = page
        if let screen = NSScreen.main {
            window.setFrameTopLeftPoint(NSPoint(x: screen.frame.minX + 140, y: screen.frame.maxY - 70))
        }
        self.window = window
        page.uiDelegate = self
        page.navigationDelegate = self
        load()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Another app came to the front. Wait a moment, so that a brief flicker of focus does not count.
    func applicationDidResignActive(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.closeUnlessInUse() }
    }

    /// Close, unless the user is back, a question is waiting for an answer, or typed text would be lost.
    private func closeUnlessInUse() {
        guard !NSApp.isActive, NSApp.modalWindow == nil else { return }
        page.evaluateJavaScript("hasUnfinishedInput()") { result, _ in
            if result as? Bool != true, !NSApp.isActive, NSApp.modalWindow == nil { NSApp.terminate(nil) }
        }
    }

    /// WeightRoom.app was opened again while this window is showing. The monitor may have been quit from the page.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        DispatchQueue.global().async {
            guard !Launcher.isServing() else { return }
            Launcher.spawn(["menubar"])
            for _ in 0..<40 where !Launcher.isServing() { Thread.sleep(forTimeInterval: 0.25) }
            DispatchQueue.main.async { self.load() }
        }
        window?.makeKeyAndOrderFront(nil)
        return false
    }

    private func load() { page.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)) }

    // MARK: Page dialogs and links

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        ask(message, buttons: ["OK"]) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        ask(message, buttons: ["OK", "Cancel"], completion: completionHandler)
    }

    private func ask(_ message: String, buttons: [String], completion: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        for title in buttons { alert.addButton(withTitle: title) }
        completion(alert.runModal() == .alertFirstButtonReturn)
    }

    /// Anything other than the dashboard itself belongs in the browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let target = action.request.url, target.host != url.host, ["http", "https"].contains(target.scheme) else {
            return decisionHandler(.allow)
        }
        NSWorkspace.shared.open(target)
        decisionHandler(.cancel)
    }

    // MARK: Menu

    /// The standard menus. Without an Edit menu, copy and paste would not work in the page.
    private func menu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String, NSEvent.ModifierFlags)?]) {
            let menu = NSMenu(title: title)
            for entry in items {
                guard let (name, action, key, modifiers) = entry else {
                    menu.addItem(.separator())
                    continue
                }
                menu.addItem(withTitle: name, action: action, keyEquivalent: key).keyEquivalentModifierMask = modifiers
            }
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        add("WeightRoom", [
            ("Hide WeightRoom", #selector(NSApplication.hide(_:)), "h", .command),
            ("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            ("Show All", #selector(NSApplication.unhideAllApplications(_:)), "", .command),
            nil,
            ("Close Window", #selector(NSWindow.performClose(_:)), "w", .command),
            ("Quit", #selector(NSApplication.terminate(_:)), "q", .command),
        ])
        add("Edit", [
            ("Undo", Selector(("undo:")), "z", .command),
            ("Redo", Selector(("redo:")), "z", [.command, .shift]),
            nil,
            ("Cut", #selector(NSText.cut(_:)), "x", .command),
            ("Copy", #selector(NSText.copy(_:)), "c", .command),
            ("Paste", #selector(NSText.paste(_:)), "v", .command),
            ("Select All", #selector(NSText.selectAll(_:)), "a", .command),
        ])
        add("View", [
            ("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        return main
    }
}
