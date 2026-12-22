import Foundation

enum Tool {
    static let ps = "/bin/ps"
    static let lsof = "/usr/sbin/lsof"
    static let security = "/usr/bin/security"
    static let osascript = "/usr/bin/osascript"
    static let launchctl = "/bin/launchctl"
    static let prlctl = Shell.which("prlctl") ?? "/usr/local/bin/prlctl"
}

public enum Shell {
    struct Result {
        var status: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool
    }

    /// Run a program and collect its output. Throws only when it cannot be started.
    static func run(_ command: [String], input: String? = nil, timeout: Double,
                    environment: [String: String]? = nil, directory: URL? = nil) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = directory }

        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let stdin = input == nil ? nil : Pipe()
        process.standardInput = stdin ?? FileHandle.nullDevice

        // Waiting on a semaphore rather than waitUntilExit, which would run the caller's run loop.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        // Drain both pipes while the program runs, so that it can never block on a full pipe.
        let output = Collector(stdout.fileHandleForReading), errors = Collector(stderr.fileHandleForReading)
        if let stdin, let input {
            let writer = stdin.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)  // the program may exit without reading it all
            Thread.detachNewThread {
                try? writer.write(contentsOf: Data(input.utf8))
                try? writer.close()
            }
        }

        let timedOut = exited.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            kill(process.processIdentifier, SIGKILL)
            exited.wait()
        }
        return Result(status: process.terminationStatus, stdout: output.finish(), stderr: errors.finish(), timedOut: timedOut)
    }

    /// Output of a command, or an empty string when it is missing, fails to start or takes too long.
    static func output(_ command: [String], timeout: Double = 8) -> String {
        guard let result = try? run(command, timeout: timeout), !result.timedOut else { return "" }
        return result.stdout
    }

    /// Find a program on the PATH.
    public static func which(_ name: String) -> String? {
        for directory in (env("PATH") ?? "/usr/bin:/bin").split(separator: ":") {
            let path = "\(directory)/\(name)"
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
               FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// An environment variable, or nil when it is unset or empty.
    public static func env(_ name: String) -> String? {
        guard let value = getenv(name).map({ String(cString: $0) }), !value.isEmpty else { return nil }
        return value
    }

    /// Reads a pipe to its end on a thread of its own.
    private final class Collector {
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var data = Data()

        init(_ handle: FileHandle) {
            Thread.detachNewThread { [self] in
                while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
                    lock.lock()
                    data.append(chunk)
                    lock.unlock()
                }
                done.signal()
            }
        }

        /// The program has exited; give the reader a moment, but do not wait for grandchildren holding the pipe.
        func finish() -> String {
            _ = done.wait(timeout: .now() + 2)
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
