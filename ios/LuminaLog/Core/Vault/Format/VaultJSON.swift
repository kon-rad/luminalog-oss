import Foundation

/// A JSON object that keeps its members in the order they were read or added.
///
/// The vault codec keeps records as JSON values instead of decoding them into
/// fixed structs, so members and record types this version does not know are
/// carried through unchanged (format spec, section 2 and 9).
struct VaultJSONObject: Equatable {

    private(set) var keys: [String] = []
    private var storage: [String: VaultJSON] = [:]

    init() {}

    init(_ pairs: [(String, VaultJSON)]) {
        for (key, value) in pairs { self[key] = value }
    }

    /// Reading a missing member gives nil. Setting an existing member keeps its
    /// position; a new member is appended. Setting nil removes the member.
    subscript(key: String) -> VaultJSON? {
        get { storage[key] }
        set {
            if let newValue {
                if storage.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if storage.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    var pairs: [(key: String, value: VaultJSON)] {
        keys.map { (key: $0, value: storage[$0]!) }
    }

    var count: Int { keys.count }

    /// Member order is not part of equality.
    static func == (lhs: VaultJSONObject, rhs: VaultJSONObject) -> Bool {
        lhs.storage == rhs.storage
    }
}

extension VaultJSONObject: ExpressibleByDictionaryLiteral {
    init(dictionaryLiteral elements: (String, VaultJSON)...) { self.init(elements) }
}

/// One JSON value. Integers and other numbers are kept apart so that revision
/// numbers and millisecond times survive a round trip exactly.
indirect enum VaultJSON: Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([VaultJSON])
    case object(VaultJSONObject)

    /// Largest integer a JSON number carries exactly in every implementation.
    static let maxSafeInteger = 9_007_199_254_740_991

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    var isNumber: Bool {
        switch self {
        case .int, .double: return true
        default: return false
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [VaultJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: VaultJSONObject? {
        if case .object(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    /// The value as an integer when it is a whole number within the safe range.
    var safeInt: Int? {
        switch self {
        case .int(let value):
            return abs(value) <= Self.maxSafeInteger ? value : nil
        case .double(let value):
            guard value.isFinite, value.rounded() == value, abs(value) <= Double(Self.maxSafeInteger) else { return nil }
            return Int(value)
        default:
            return nil
        }
    }

    subscript(key: String) -> VaultJSON? {
        objectValue?[key]
    }

    static func == (lhs: VaultJSON, rhs: VaultJSON) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.object(let a), .object(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.int, .double), (.double, .int), (.double, .double): return lhs.doubleValue == rhs.doubleValue
        default: return false
        }
    }
}

extension VaultJSON: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {

    init(nilLiteral: ()) { self = .null }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(floatLiteral value: Double) { self = .double(value) }
    init(stringLiteral value: String) { self = .string(value) }
    init(arrayLiteral elements: VaultJSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, VaultJSON)...) { self = .object(VaultJSONObject(elements)) }
}

// MARK: - Encoding

extension VaultJSON {

    /// Compact JSON, the form the reference writes inside sealed objects.
    func encodedString() -> String {
        var out = ""
        write(to: &out, indent: nil, depth: 0)
        return out
    }

    /// Two-space indented JSON with a final newline, the form the reference
    /// writes for the header and the pointer.
    func encodedPrettyData() -> Data {
        var out = ""
        write(to: &out, indent: 2, depth: 0)
        out.append("\n")
        return Data(out.utf8)
    }

    private func write(to out: inout String, indent: Int?, depth: Int) {
        switch self {
        case .null:
            out.append("null")
        case .bool(let value):
            out.append(value ? "true" : "false")
        case .int(let value):
            out.append(String(value))
        case .double(let value):
            out.append(Self.encodeNumber(value))
        case .string(let value):
            Self.writeString(value, to: &out)
        case .array(let values):
            if values.isEmpty {
                out.append("[]")
                return
            }
            out.append("[")
            for (index, value) in values.enumerated() {
                if index > 0 { out.append(",") }
                Self.newline(&out, indent: indent, depth: depth + 1)
                value.write(to: &out, indent: indent, depth: depth + 1)
            }
            Self.newline(&out, indent: indent, depth: depth)
            out.append("]")
        case .object(let object):
            if object.count == 0 {
                out.append("{}")
                return
            }
            out.append("{")
            for (index, pair) in object.pairs.enumerated() {
                if index > 0 { out.append(",") }
                Self.newline(&out, indent: indent, depth: depth + 1)
                Self.writeString(pair.key, to: &out)
                out.append(indent == nil ? ":" : ": ")
                pair.value.write(to: &out, indent: indent, depth: depth + 1)
            }
            Self.newline(&out, indent: indent, depth: depth)
            out.append("}")
        }
    }

    private static func newline(_ out: inout String, indent: Int?, depth: Int) {
        guard let indent else { return }
        out.append("\n")
        out.append(String(repeating: " ", count: indent * depth))
    }

    private static func encodeNumber(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        if value.rounded() == value, abs(value) < 1e15 { return String(Int(value)) }
        return "\(value)"
    }

    private static func writeString(_ value: String, to out: inout String) {
        out.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0..<0x20:
                let hex = String(scalar.value, radix: 16)
                out.append("\\u" + String(repeating: "0", count: 4 - hex.count) + hex)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out.append("\"")
    }
}

// MARK: - Decoding

extension VaultJSON {

    struct ParseError: Error {}

    /// Strict RFC 8259 parse of UTF-8 bytes. Throws on malformed UTF-8, on a
    /// byte order mark and on anything after the value.
    static func parse(_ data: Data) throws -> VaultJSON {
        guard String(data: data, encoding: .utf8) != nil else { throw ParseError() }
        var parser = Parser(bytes: [UInt8](data))
        return try parser.parseDocument()
    }

    static func parse(_ text: String) throws -> VaultJSON {
        var parser = Parser(bytes: [UInt8](text.utf8))
        return try parser.parseDocument()
    }

    private struct Parser {
        let bytes: [UInt8]
        var pos = 0
        static let maxDepth = 512

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func parseDocument() throws -> VaultJSON {
            skipWhitespace()
            let value = try parseValue(depth: 0)
            skipWhitespace()
            guard pos == bytes.count else { throw ParseError() }
            return value
        }

        private mutating func skipWhitespace() {
            while pos < bytes.count {
                switch bytes[pos] {
                case 0x20, 0x09, 0x0A, 0x0D: pos += 1
                default: return
                }
            }
        }

        private mutating func expect(_ literal: String) throws {
            let wanted = [UInt8](literal.utf8)
            guard pos + wanted.count <= bytes.count, Array(bytes[pos..<pos + wanted.count]) == wanted else {
                throw ParseError()
            }
            pos += wanted.count
        }

        private mutating func parseValue(depth: Int) throws -> VaultJSON {
            guard depth < Self.maxDepth, pos < bytes.count else { throw ParseError() }
            switch bytes[pos] {
            case UInt8(ascii: "{"): return try parseObject(depth: depth)
            case UInt8(ascii: "["): return try parseArray(depth: depth)
            case UInt8(ascii: "\""): return .string(try parseString())
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            case UInt8(ascii: "n"): try expect("null"); return .null
            default: return try parseNumber()
            }
        }

        private mutating func parseObject(depth: Int) throws -> VaultJSON {
            pos += 1
            var object = VaultJSONObject()
            skipWhitespace()
            if pos < bytes.count, bytes[pos] == UInt8(ascii: "}") {
                pos += 1
                return .object(object)
            }
            while true {
                skipWhitespace()
                guard pos < bytes.count, bytes[pos] == UInt8(ascii: "\"") else { throw ParseError() }
                let key = try parseString()
                skipWhitespace()
                guard pos < bytes.count, bytes[pos] == UInt8(ascii: ":") else { throw ParseError() }
                pos += 1
                skipWhitespace()
                object[key] = try parseValue(depth: depth + 1)
                skipWhitespace()
                guard pos < bytes.count else { throw ParseError() }
                if bytes[pos] == UInt8(ascii: ",") {
                    pos += 1
                } else if bytes[pos] == UInt8(ascii: "}") {
                    pos += 1
                    return .object(object)
                } else {
                    throw ParseError()
                }
            }
        }

        private mutating func parseArray(depth: Int) throws -> VaultJSON {
            pos += 1
            var values: [VaultJSON] = []
            skipWhitespace()
            if pos < bytes.count, bytes[pos] == UInt8(ascii: "]") {
                pos += 1
                return .array(values)
            }
            while true {
                skipWhitespace()
                values.append(try parseValue(depth: depth + 1))
                skipWhitespace()
                guard pos < bytes.count else { throw ParseError() }
                if bytes[pos] == UInt8(ascii: ",") {
                    pos += 1
                } else if bytes[pos] == UInt8(ascii: "]") {
                    pos += 1
                    return .array(values)
                } else {
                    throw ParseError()
                }
            }
        }

        private mutating func parseHex4() throws -> UInt32 {
            guard pos + 4 <= bytes.count else { throw ParseError() }
            var value: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[pos]
                let digit: UInt32
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a")) + 10
                case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A")) + 10
                default: throw ParseError()
                }
                value = value << 4 | digit
                pos += 1
            }
            return value
        }

        private mutating func parseString() throws -> String {
            pos += 1
            var out: [UInt8] = []
            while true {
                guard pos < bytes.count else { throw ParseError() }
                let byte = bytes[pos]
                pos += 1
                switch byte {
                case UInt8(ascii: "\""):
                    guard let text = String(bytes: out, encoding: .utf8) else { throw ParseError() }
                    return text
                case UInt8(ascii: "\\"):
                    guard pos < bytes.count else { throw ParseError() }
                    let escape = bytes[pos]
                    pos += 1
                    switch escape {
                    case UInt8(ascii: "\""): out.append(0x22)
                    case UInt8(ascii: "\\"): out.append(0x5C)
                    case UInt8(ascii: "/"): out.append(0x2F)
                    case UInt8(ascii: "b"): out.append(0x08)
                    case UInt8(ascii: "f"): out.append(0x0C)
                    case UInt8(ascii: "n"): out.append(0x0A)
                    case UInt8(ascii: "r"): out.append(0x0D)
                    case UInt8(ascii: "t"): out.append(0x09)
                    case UInt8(ascii: "u"):
                        var code = try parseHex4()
                        if (0xD800..<0xDC00).contains(code),
                           pos + 1 < bytes.count, bytes[pos] == UInt8(ascii: "\\"), bytes[pos + 1] == UInt8(ascii: "u") {
                            let saved = pos
                            pos += 2
                            let low = try parseHex4()
                            if (0xDC00..<0xE000).contains(low) {
                                code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                            } else {
                                pos = saved
                            }
                        }
                        // A lone surrogate has no Swift String form; U+FFFD stands in.
                        let scalar = Unicode.Scalar(code) ?? Unicode.Scalar(0xFFFD)!
                        out.append(contentsOf: Array(String(Character(scalar)).utf8))
                    default:
                        throw ParseError()
                    }
                case 0..<0x20:
                    throw ParseError()
                default:
                    out.append(byte)
                }
            }
        }

        private mutating func parseNumber() throws -> VaultJSON {
            let start = pos
            var isInteger = true
            func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
            if pos < bytes.count, bytes[pos] == UInt8(ascii: "-") { pos += 1 }
            guard pos < bytes.count, isDigit(bytes[pos]) else { throw ParseError() }
            if bytes[pos] == UInt8(ascii: "0") {
                pos += 1
            } else {
                while pos < bytes.count, isDigit(bytes[pos]) { pos += 1 }
            }
            if pos < bytes.count, bytes[pos] == UInt8(ascii: ".") {
                isInteger = false
                pos += 1
                guard pos < bytes.count, isDigit(bytes[pos]) else { throw ParseError() }
                while pos < bytes.count, isDigit(bytes[pos]) { pos += 1 }
            }
            if pos < bytes.count, bytes[pos] == UInt8(ascii: "e") || bytes[pos] == UInt8(ascii: "E") {
                isInteger = false
                pos += 1
                if pos < bytes.count, bytes[pos] == UInt8(ascii: "+") || bytes[pos] == UInt8(ascii: "-") { pos += 1 }
                guard pos < bytes.count, isDigit(bytes[pos]) else { throw ParseError() }
                while pos < bytes.count, isDigit(bytes[pos]) { pos += 1 }
            }
            let token = String(decoding: bytes[start..<pos], as: UTF8.self)
            if isInteger, let value = Int(token) { return .int(value) }
            guard let value = Double(token) else { throw ParseError() }
            return .double(value)
        }
    }
}
