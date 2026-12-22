import Foundation

enum Notifications {
    /// Whether the settings let a notification of this level through right now.
    static func allowed(_ level: Level, settings: Settings, at time: String = clock(now())) -> Bool {
        let wanted = settings.notifyLevel
        if wanted == "off" || (wanted == "act_now" && level != .actNow) { return false }
        let (start, end) = settings.quietHours
        if start.isEmpty || end.isEmpty { return true }
        let quiet = start <= end ? (start <= time && time < end) : (time >= start || time < end)  // may span midnight
        return !quiet
    }

    static func show(_ title: String, _ message: String) {
        _ = Shell.output([Tool.osascript, "-e", "on run argv",
                          "-e", "display notification (item 1 of argv) with title (item 2 of argv)",
                          "-e", "end run", message, title])
    }
}
