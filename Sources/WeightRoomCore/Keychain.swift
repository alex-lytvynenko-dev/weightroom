import Foundation

/// The Anthropic API key in the macOS Keychain (never in a file, never on a command line).
///
/// Goes through `/usr/bin/security` rather than the Keychain API: the item then stays readable after the
/// app is rebuilt, without macOS asking for permission each time.
final class Keychain {
    private static let service = "weightroom", account = "anthropic-api-key"
    private static let keyFormat = Pattern(#"sk-ant-[A-Za-z0-9_\-]{20,300}"#)

    private let lock = NSLock()
    private var cache: (t: Double, key: String)?

    /// The saved key, else `ANTHROPIC_API_KEY`, else empty.
    func key() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let cache, now() - cache.t < 30 { return cache.key }
        let saved = Shell.output([Tool.security, "find-generic-password", "-s", Self.service, "-a", Self.account, "-w"]).trimmed
        let key = saved.isEmpty ? Shell.env("ANTHROPIC_API_KEY") ?? "" : saved
        cache = (now(), key)
        return key
    }

    /// "sk-ant-…" and the last four characters, for display.
    func hint() -> String? {
        let key = key()
        return key.isEmpty ? nil : "sk-ant-…\(key.suffix(4))"
    }

    func save(_ key: String) throws {
        guard Self.keyFormat.matchesAll(of: key) else {
            throw Failure("That does not look like an Anthropic API key (it should start with sk-ant-).")
        }
        let command = "add-generic-password -s \(Self.service) -a \(Self.account) -w \"\(key)\" -U\n"
        let result = try Shell.run([Tool.security, "-i"], input: command, timeout: 10)
        guard result.status == 0, !result.timedOut else {
            let detail = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmed.limited(to: 150)
            throw Failure("Could not store the key in the Keychain: \(detail)")
        }
        forget()
    }

    func delete() {
        _ = Shell.output([Tool.security, "delete-generic-password", "-s", Self.service, "-a", Self.account])
        forget()
    }

    private func forget() {
        lock.lock()
        cache = nil
        lock.unlock()
    }
}
