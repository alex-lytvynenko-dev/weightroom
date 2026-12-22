import Foundation

/// Start at login, through a LaunchAgent.
public enum LoginItem {
    private static let label = "local.weightroom"

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: Paths.loginItem.path) }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try write()
        } else {
            _ = Shell.output([Tool.launchctl, "bootout", "gui/\(getuid())/\(label)"])
            if isEnabled { try FileManager.default.removeItem(at: Paths.loginItem) }
        }
    }

    /// Point an existing login item at this copy of the program. Used by install.sh; does nothing when it is off.
    public static func refresh() throws {
        if isEnabled { try write() }
    }

    private static func write() throws {
        let path = "\(Paths.home.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let agent: [String: Any] = [
            "Label": label,
            "ProgramArguments": [Paths.executable.path, "menubar"],
            "RunAtLoad": true,
            "EnvironmentVariables": ["PATH": path, "USER": NSUserName()],
            "StandardOutPath": Paths.log.path,
            "StandardErrorPath": Paths.log.path,
        ]
        try FileManager.default.createDirectory(at: Paths.loginItem.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0).write(to: Paths.loginItem)
    }
}
