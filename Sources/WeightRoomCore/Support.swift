import Foundation

public let bytesPerGB = 1_073_741_824.0

// MARK: - Numbers

extension Double {
    /// Round to `places` decimals, exactly (0.125 -> 0.12, not a binary approximation of it).
    func rounded(_ places: Int) -> Double { Double(fixed(places)) ?? self }

    /// Fixed-point text: `(3.14159).fixed(1)` is "3.1".
    public func fixed(_ places: Int) -> String { String(format: "%.\(places)f", self) }

    /// Shortest sensible text: 10 rather than 10.0.
    public var short: String { String(format: "%g", self) }

    /// As a whole percentage: 0.081 is "8%".
    var percent: String { "\((self * 100).fixed(0))%" }
}

// MARK: - Text

/// A compiled regular expression with the two operations this program needs.
struct Pattern {
    private let regex: NSRegularExpression

    init(_ pattern: String, ignoreCase: Bool = false) {
        // Patterns are compile-time constants, so a bad one is a programming error.
        regex = try! NSRegularExpression(pattern: pattern, options: ignoreCase ? [.caseInsensitive] : [])
    }

    func matches(_ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Whether the pattern covers the whole text.
    func matchesAll(of text: String) -> Bool {
        let whole = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: .anchored, range: whole)?.range == whole
    }

    /// The first match as [whole match, group 1, group 2, ...].
    func groups(in text: String) -> [String]? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { i in
            Range(match.range(at: i), in: text).map { String(text[$0]) } ?? ""
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The part after the last slash; empty when the path ends in one.
    var baseName: String { String(self[(lastIndex(of: "/").map(index(after:)) ?? startIndex)...]) }

    var lines: [Substring] { split(whereSeparator: \.isNewline) }

    func limited(to count: Int) -> String { String(prefix(count)) }
}

extension Sequence {
    /// Largest first; equal elements keep their order.
    func sortedDescending(by key: (Element) -> Double) -> [Element] {
        enumerated().sorted { a, b in
            let (ka, kb) = (key(a.element), key(b.element))
            return ka == kb ? a.offset < b.offset : ka > kb
        }.map(\.element)
    }
}

// MARK: - Time

public func now() -> Double { Date().timeIntervalSince1970 }

/// Local wall-clock time as "HH:mm".
public func clock(_ t: Double, seconds: Bool = false) -> String {
    let c = Calendar.current.dateComponents([.hour, .minute, .second], from: Date(timeIntervalSince1970: t))
    let hm = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    return seconds ? hm + String(format: ":%02d", c.second ?? 0) : hm
}

func startOfMonth() -> Double {
    let calendar = Calendar.current
    let start = calendar.date(from: calendar.dateComponents([.year, .month], from: Date()))
    return (start ?? Date()).timeIntervalSince1970
}

// MARK: - Logging

public func logError(_ message: String) { FileHandle.standardError.write(Data("[weightroom] \(message)\n".utf8)) }

public func logInfo(_ message: String) { FileHandle.standardOutput.write(Data("[weightroom] \(message)\n".utf8)) }

// MARK: - Errors

/// An error whose text is meant for the person using the app.
public struct Failure: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ description: String) { self.description = description }
    public var errorDescription: String? { description }
}
