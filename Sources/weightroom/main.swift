import Foundation
import WeightRoomCore

// One program with three faces:
//   weightroom [flags]        the dashboard server, for use in a browser
//   weightroom menubar        the menu bar app
//   weightroom window [url]   the dashboard in a window
// WeightRoom.app starts the program without arguments: menu bar app plus window.

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn") }

// The main program runs on the main thread; say so to the compiler, AppKit needs it.
MainActor.assumeIsolated {
    switch arguments.first {
    case nil where Paths.isApp:
        Launcher.run()
    case "menubar":
        MenuBarApp.run(openWindow: false)
    case "window":
        WindowApp.run(url: arguments.dropFirst().first ?? Launcher.url)
    case "refresh-login-item":  // used by install.sh
        do {
            try LoginItem.refresh()
        } catch {
            logError("could not update the login item: \(error.localizedDescription)")
            exit(1)
        }
    default:
        CommandLineApp.run(Array(arguments))
    }
}
