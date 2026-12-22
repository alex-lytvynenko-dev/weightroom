import Foundation

public enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    /// Settings, check history and usage ledger.
    public static let data: URL = Shell.env("WEIGHTROOM_DATA_DIR").map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent("Library/Application Support/weightroom")

    static var settings: URL { data.appendingPathComponent("settings.json") }
    static var checks: URL { data.appendingPathComponent("checks.jsonl") }
    static var usage: URL { data.appendingPathComponent("usage.jsonl") }

    public static let log = home.appendingPathComponent("Library/Logs/weightroom.log")
    static let loginItem = home.appendingPathComponent("Library/LaunchAgents/local.weightroom.plist")

    /// This program's own file, inside WeightRoom.app when installed.
    public static let executable: URL = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
        .resolvingSymlinksInPath()

    /// True when running from WeightRoom.app rather than from the build folder.
    public static let isApp = Bundle.main.bundleURL.pathExtension == "app"

    /// The source folder: noted in the app by install.sh, otherwise found above the build folder.
    static let project: URL? = {
        if let path = Bundle.main.object(forInfoDictionaryKey: "WeightRoomSourceFolder") as? String {
            return URL(fileURLWithPath: path)
        }
        var folder = executable.deletingLastPathComponent()
        while folder.path != "/" {
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("Package.swift").path) { return folder }
            folder.deleteLastPathComponent()
        }
        return nil
    }()

    /// The dashboard page: the app's own copy, or the one in the source folder.
    static func dashboardPage() -> Data? {
        let candidates = [isApp ? Bundle.main.url(forResource: "index", withExtension: "html") : nil,
                          project?.appendingPathComponent("index.html")]
        return candidates.compactMap { $0 }.lazy.compactMap { try? Data(contentsOf: $0) }.first
    }

    /// Append one line to a file, creating it and its folder when needed. Best effort: history is not worth failing for.
    static func append(_ line: String, to file: URL) {
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    /// Every line of a JSON-lines file; empty when the file is missing or damaged. `last` keeps only the final lines.
    static func readLines(_ file: URL, last: Int = .max) -> [JSON] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return (try? text.split(separator: "\n").suffix(last).filter { !$0.allSatisfy(\.isWhitespace) }
            .map { try JSON.parse(String($0)) }) ?? []
    }

    /// Load `NAME=value` lines from `.env` in the source folder and `~/.config/weightroom/env`.
    /// Variables that are already set win.
    public static func loadEnvironmentFiles() {
        let line = Pattern(#"^\s*(?:export\s+)?([A-Z_][A-Z0-9_]*)\s*=\s*(.*?)\s*$"#)
        let files = [project?.appendingPathComponent(".env"), home.appendingPathComponent(".config/weightroom/env")]
        for file in files.compactMap({ $0 }) {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for row in text.lines {
                guard let g = line.groups(in: String(row)) else { continue }
                setenv(g[1], g[2].trimmingCharacters(in: CharacterSet(charactersIn: "'\"")), 0)
            }
        }
    }
}
