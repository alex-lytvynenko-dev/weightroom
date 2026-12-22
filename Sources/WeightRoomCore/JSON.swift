import Foundation

/// A JSON value that keeps key order and the difference between `5` and `5.0`.
///
/// Foundation's JSON types lose both. They matter here because history and settings files written by
/// earlier versions must round-trip unchanged, and Claude should always see its keys in the same order.
public enum JSON: Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSON])
    case object(OrderedMap<JSON>)
}

/// A small dictionary that remembers insertion order.
public struct OrderedMap<Value> {
    public private(set) var keys: [String] = []
    private var storage: [String: Value] = [:]

    public init() {}

    public init(_ pairs: [(String, Value)]) {
        for (key, value) in pairs { self[key] = value }
    }

    public subscript(key: String) -> Value? {
        get { storage[key] }
        set {
            if let newValue {
                if storage.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if storage.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public var isEmpty: Bool { keys.isEmpty }
    public var pairs: [(key: String, value: Value)] { keys.map { ($0, storage[$0]!) } }

    public func mapValues<T>(_ transform: (Value) -> T) -> OrderedMap<T> {
        OrderedMap<T>(pairs.map { ($0.key, transform($0.value)) })
    }
}

extension OrderedMap: Equatable where Value: Equatable {
    /// Like JSON objects, two maps are equal when they hold the same entries, in any order.
    public static func == (a: OrderedMap, b: OrderedMap) -> Bool { a.storage == b.storage }
}

extension OrderedMap: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, Value)...) { self.init(elements) }
}

// MARK: - Building values

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSON)...) { self = .object(OrderedMap(elements)) }

    public init(_ value: String?) { self = value.map(JSON.string) ?? .null }
    public init(_ value: Double?) { self = value.map(JSON.double) ?? .null }
    public init(_ value: Int?) { self = value.map(JSON.int) ?? .null }
    public init(_ values: [String]) { self = .array(values.map(JSON.string)) }
    public init(_ map: OrderedMap<Double>) { self = .object(map.mapValues(JSON.double)) }
    public init(_ map: OrderedMap<String>) { self = .object(map.mapValues(JSON.string)) }
}

// MARK: - Reading values

extension JSON {
    /// The value for `key`, or nil when this is not an object or the key is missing. An explicit `null` is `.null`.
    public subscript(key: String) -> JSON? {
        get {
            if case .object(let map) = self { return map[key] }
            return nil
        }
        set {
            guard case .object(var map) = self else { return }
            map[key] = newValue
            self = .object(map)
        }
    }

    public var string: String? { if case .string(let s) = self { return s } else { return nil } }
    public var bool: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    public var array: [JSON]? { if case .array(let a) = self { return a } else { return nil } }
    public var object: OrderedMap<JSON>? { if case .object(let o) = self { return o } else { return nil } }
    public var isNull: Bool { self == .null }

    /// A real JSON number (not a boolean or a numeric string).
    public var number: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }

    /// Lenient conversion for user input: numbers, booleans and numeric strings.
    public var lenientNumber: Double? {
        switch self {
        case .bool(let b): return b ? 1 : 0
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return number
        }
    }

    /// Whether the value counts as "something": not null, false, zero or empty.
    public var isTruthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .object(let o): return !o.isEmpty
        }
    }

    /// Plain text for display: strings as they are, everything else as JSON.
    public var text: String { string ?? serialized() }
}

// MARK: - Writing

extension JSON {
    /// Serialise to ASCII-only JSON. With `indent`, one item per line; otherwise a single line.
    public func serialized(indent: Int? = nil) -> String {
        var out = ""
        write(to: &out, indent: indent, level: 0)
        return out
    }

    private func write(to out: inout String, indent: Int?, level: Int) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let i): out += String(i)
        case .double(let d): out += d.isFinite ? "\(d)" : "null"
        case .string(let s): JSON.writeQuoted(s, to: &out)
        case .array(let items):
            JSON.writeList(items, open: "[", close: "]", to: &out, indent: indent, level: level) { item, out in
                item.write(to: &out, indent: indent, level: level + 1)
            }
        case .object(let map):
            JSON.writeList(map.pairs, open: "{", close: "}", to: &out, indent: indent, level: level) { pair, out in
                JSON.writeQuoted(pair.key, to: &out)
                out += ": "
                pair.value.write(to: &out, indent: indent, level: level + 1)
            }
        }
    }

    private static func writeList<T>(_ items: [T], open: String, close: String, to out: inout String,
                                     indent: Int?, level: Int, item write: (T, inout String) -> Void) {
        out += open
        for (i, item) in items.enumerated() {
            if i > 0 { out += indent == nil ? ", " : "," }
            if let indent { out += "\n" + String(repeating: " ", count: indent * (level + 1)) }
            write(item, &out)
        }
        if let indent, !items.isEmpty { out += "\n" + String(repeating: " ", count: indent * level) }
        out += close
    }

    private static func writeQuoted(_ s: String, to out: inout String) {
        out += "\""
        for unit in s.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x20...0x7E: out.unicodeScalars.append(Unicode.Scalar(UInt8(unit)))
            default: out += String(format: "\\u%04x", Int(unit))
            }
        }
        out += "\""
    }
}

// MARK: - Parsing

public struct JSONError: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public var errorDescription: String? { description }
}

extension JSON {
    public static func parse(_ text: String) throws -> JSON { try parse(Data(text.utf8)) }

    public static func parse(_ data: Data) throws -> JSON {
        var parser = Parser(bytes: [UInt8](data))
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.atEnd else { throw parser.error("extra data") }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var pos = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var atEnd: Bool { pos >= bytes.count }
        var peek: UInt8? { pos < bytes.count ? bytes[pos] : nil }

        func error(_ message: String) -> JSONError { JSONError(description: "invalid JSON: \(message) at byte \(pos)") }

        mutating func skipSpace() {
            while let c = peek, c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { pos += 1 }
        }

        mutating func take(_ character: Character) -> Bool {
            guard peek == character.asciiValue else { return false }
            pos += 1
            return true
        }

        mutating func value(depth: Int) throws -> JSON {
            guard depth < 200 else { throw error("nested too deeply") }
            skipSpace()
            switch peek {
            case UInt8(ascii: "{"): return try object(depth: depth)
            case UInt8(ascii: "["): return try array(depth: depth)
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): return try literal("true", .bool(true))
            case UInt8(ascii: "f"): return try literal("false", .bool(false))
            case UInt8(ascii: "n"): return try literal("null", .null)
            default: return try number()
            }
        }

        mutating func literal(_ word: String, _ value: JSON) throws -> JSON {
            guard bytes[pos...].starts(with: Array(word.utf8)) else { throw error("unexpected token") }
            pos += word.utf8.count
            return value
        }

        mutating func object(depth: Int) throws -> JSON {
            pos += 1
            var map = OrderedMap<JSON>()
            skipSpace()
            if take("}") { return .object(map) }
            repeat {
                skipSpace()
                guard peek == UInt8(ascii: "\"") else { throw error("expected a key") }
                let key = try string()
                skipSpace()
                guard take(":") else { throw error("expected ':'") }
                map[key] = try value(depth: depth + 1)
                skipSpace()
            } while take(",")
            guard take("}") else { throw error("expected '}'") }
            return .object(map)
        }

        mutating func array(depth: Int) throws -> JSON {
            pos += 1
            var items: [JSON] = []
            skipSpace()
            if take("]") { return .array(items) }
            repeat {
                items.append(try value(depth: depth + 1))
                skipSpace()
            } while take(",")
            guard take("]") else { throw error("expected ']'") }
            return .array(items)
        }

        mutating func number() throws -> JSON {
            let start = pos
            func isDigit(_ c: UInt8?) -> Bool { c.map { $0 >= 0x30 && $0 <= 0x39 } ?? false }
            _ = take("-")
            guard isDigit(peek) else { throw error("unexpected token") }
            if !take("0") { while isDigit(peek) { pos += 1 } }
            var isInteger = true
            if peek == UInt8(ascii: "."), pos + 1 < bytes.count, isDigit(bytes[pos + 1]) {
                isInteger = false
                pos += 1
                while isDigit(peek) { pos += 1 }
            }
            if peek == UInt8(ascii: "e") || peek == UInt8(ascii: "E") {
                isInteger = false
                pos += 1
                if !take("+") { _ = take("-") }
                guard isDigit(peek) else { throw error("bad exponent") }
                while isDigit(peek) { pos += 1 }
            }
            let text = String(decoding: bytes[start..<pos], as: UTF8.self)
            if isInteger, let i = Int(text) { return .int(i) }
            guard let d = Double(text) else { throw error("bad number") }
            return .double(d)
        }

        mutating func string() throws -> String {
            pos += 1
            var units: [UInt8] = []
            while let c = peek {
                pos += 1
                switch c {
                case UInt8(ascii: "\""):
                    return String(decoding: units, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    guard let e = peek else { throw error("unfinished escape") }
                    pos += 1
                    switch e {
                    case UInt8(ascii: "n"): units.append(0x0A)
                    case UInt8(ascii: "t"): units.append(0x09)
                    case UInt8(ascii: "r"): units.append(0x0D)
                    case UInt8(ascii: "b"): units.append(0x08)
                    case UInt8(ascii: "f"): units.append(0x0C)
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): units.append(e)
                    case UInt8(ascii: "u"): units.append(contentsOf: String(try unicodeEscape()).utf8)
                    default: throw error("bad escape")
                    }
                case 0..<0x20: throw error("control character in string")
                default: units.append(c)
                }
            }
            throw error("unterminated string")
        }

        mutating func hex4() throws -> UInt32 {
            guard pos + 4 <= bytes.count,
                  bytes[pos..<pos + 4].allSatisfy({ Character(Unicode.Scalar($0)).isHexDigit }),
                  let v = UInt32(String(decoding: bytes[pos..<pos + 4], as: UTF8.self), radix: 16)
            else { throw error("bad \\u escape") }
            pos += 4
            return v
        }

        mutating func unicodeEscape() throws -> Character {
            let first = try hex4()
            if (0xD800..<0xDC00).contains(first), peek == UInt8(ascii: "\\"), pos + 1 < bytes.count,
               bytes[pos + 1] == UInt8(ascii: "u") {
                let mark = pos
                pos += 2
                let second = try hex4()
                if (0xDC00..<0xE000).contains(second),
                   let scalar = Unicode.Scalar(0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)) {
                    return Character(scalar)
                }
                pos = mark  // not a pair: read the second escape on its own
            }
            return Character(Unicode.Scalar(first) ?? "\u{FFFD}")
        }
    }
}
