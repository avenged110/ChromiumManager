// MARK: - JSON.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Lossless JSON value. Numbers keep their exact source text and objects keep their key order,
/// so rewriting a Chromium prefs file changes nothing except the paths we deliberately touch.
/// Sendable is declared explicitly: inferring it for this recursive type sends the compiler into a
/// circular reference in incremental (Debug) builds.
indirect enum JSON: Sendable {
    case object([(String, JSON)])
    case array([JSON])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    // MARK: Parsing

    static func parse(_ data: Data) throws -> JSON {
        var p = Parser(bytes: [UInt8](data))
        p.skipWhitespace()
        let value = try p.parseValue()
        p.skipWhitespace()
        guard p.pos == p.bytes.count else { throw p.error("trailing characters") }
        return value
    }

    static func read(_ url: URL) throws -> JSON {
        do { return try parse(try Data(contentsOf: url)) }
        catch let e as JSONError { throw ManagerError("\(url.lastPathComponent) is not valid JSON: \(e.message)") }
    }

    // MARK: Serialization

    /// Serializes the way Chromium's JSONWriter does (compact, `<` and U+2028/9 escaped).
    /// `sortKeys` is needed when reproducing Chromium's pref MACs, whose dictionaries are sorted.
    func serialized(sortKeys: Bool = false) -> String {
        var out = ""
        write(into: &out, sortKeys: sortKeys)
        return out
    }

    var data: Data { Data(serialized().utf8) }

    private func write(into out: inout String, sortKeys: Bool) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n): out += n
        case .string(let s): JSON.escape(s, into: &out)
        case .array(let items):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                item.write(into: &out, sortKeys: sortKeys)
            }
            out += "]"
        case .object(let pairs):
            let ordered = sortKeys ? pairs.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) } : pairs
            out += "{"
            for (i, (k, v)) in ordered.enumerated() {
                if i > 0 { out += "," }
                JSON.escape(k, into: &out)
                out += ":"
                v.write(into: &out, sortKeys: sortKeys)
            }
            out += "}"
        }
    }

    private static func escape(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "<": out += "\\u003C"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }

    // MARK: Access

    subscript(key: String) -> JSON? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.last(where: { $0.0 == key })?.1
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var arrayValue: [JSON]? { if case .array(let a) = self { return a }; return nil }

    func value(at path: String) -> JSON? {
        var node: JSON? = self
        for key in path.split(separator: ".") { node = node?[String(key)] }
        return node
    }

    /// Sets `value` at a dotted path, creating intermediate objects. `nil` removes the key.
    /// Throws if an intermediate node exists but is not an object.
    mutating func set(_ path: String, _ value: JSON?) throws {
        try set(path.split(separator: ".").map(String.init)[...], value, fullPath: path)
    }

    private mutating func set(_ keys: ArraySlice<String>, _ value: JSON?, fullPath: String) throws {
        guard case .object(var pairs) = self else {
            throw ManagerError("Cannot set \(fullPath): a parent value is not an object")
        }
        let key = keys.first!
        let index = pairs.firstIndex(where: { $0.0 == key })
        if keys.count == 1 {
            if let value {
                if let index { pairs[index].1 = value } else { pairs.append((key, value)) }
            } else if let index {
                pairs.remove(at: index)
            }
        } else {
            if index == nil && value == nil { return }
            var child = index.map { pairs[$0].1 } ?? .object([])
            try child.set(keys.dropFirst(), value, fullPath: fullPath)
            if let index { pairs[index].1 = child } else { pairs.append((key, child)) }
        }
        self = .object(pairs)
    }
}

/// Semantic equality: object key order is ignored, numbers compare by exact text.
extension JSON: Equatable {
    static func == (a: JSON, b: JSON) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case let (.bool(x), .bool(y)): return x == y
        case let (.number(x), .number(y)): return x == y
        case let (.string(x), .string(y)): return x == y
        case let (.array(x), .array(y)): return x == y
        case let (.object(x), .object(y)):
            guard x.count == y.count else { return false }
            let dy = Dictionary(y, uniquingKeysWith: { _, last in last })
            return x.allSatisfy { dy[$0.0] == $0.1 }
        default: return false
        }
    }
}

struct JSONError: Error { let message: String }

private struct Parser {
    let bytes: [UInt8]
    var pos = 0

    func error(_ msg: String) -> JSONError { JSONError(message: "\(msg) at byte \(pos)") }

    mutating func skipWhitespace() {
        while pos < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[pos]) { pos += 1 }
    }

    mutating func parseValue() throws -> JSON {
        guard pos < bytes.count else { throw error("unexpected end") }
        switch bytes[pos] {
        case UInt8(ascii: "{"): return try parseObject()
        case UInt8(ascii: "["): return try parseArray()
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"): try literal("true"); return .bool(true)
        case UInt8(ascii: "f"): try literal("false"); return .bool(false)
        case UInt8(ascii: "n"): try literal("null"); return .null
        default: return try parseNumber()
        }
    }

    mutating func literal(_ word: String) throws {
        let w = Array(word.utf8)
        guard pos + w.count <= bytes.count, Array(bytes[pos..<pos + w.count]) == w else { throw error("invalid literal") }
        pos += w.count
    }

    mutating func parseNumber() throws -> JSON {
        let start = pos
        while pos < bytes.count, "+-0123456789.eE".utf8.contains(bytes[pos]) { pos += 1 }
        guard pos > start, let text = String(bytes: bytes[start..<pos], encoding: .utf8),
              Double(text) != nil else { throw error("invalid number") }
        return .number(text)
    }

    mutating func parseObject() throws -> JSON {
        pos += 1
        var pairs: [(String, JSON)] = []
        skipWhitespace()
        if pos < bytes.count, bytes[pos] == UInt8(ascii: "}") { pos += 1; return .object(pairs) }
        while true {
            skipWhitespace()
            guard pos < bytes.count, bytes[pos] == UInt8(ascii: "\"") else { throw error("expected key") }
            let key = try parseString()
            skipWhitespace()
            guard pos < bytes.count, bytes[pos] == UInt8(ascii: ":") else { throw error("expected ':'") }
            pos += 1
            skipWhitespace()
            pairs.append((key, try parseValue()))
            skipWhitespace()
            guard pos < bytes.count else { throw error("unexpected end") }
            if bytes[pos] == UInt8(ascii: ",") { pos += 1; continue }
            if bytes[pos] == UInt8(ascii: "}") { pos += 1; return .object(pairs) }
            throw error("expected ',' or '}'")
        }
    }

    mutating func parseArray() throws -> JSON {
        pos += 1
        var items: [JSON] = []
        skipWhitespace()
        if pos < bytes.count, bytes[pos] == UInt8(ascii: "]") { pos += 1; return .array(items) }
        while true {
            skipWhitespace()
            items.append(try parseValue())
            skipWhitespace()
            guard pos < bytes.count else { throw error("unexpected end") }
            if bytes[pos] == UInt8(ascii: ",") { pos += 1; continue }
            if bytes[pos] == UInt8(ascii: "]") { pos += 1; return .array(items) }
            throw error("expected ',' or ']'")
        }
    }

    mutating func parseString() throws -> String {
        pos += 1
        var scalars = String.UnicodeScalarView()
        var raw: [UInt8] = []
        func flush() throws {
            guard !raw.isEmpty else { return }
            guard let s = String(bytes: raw, encoding: .utf8) else { throw error("invalid UTF-8") }
            scalars.append(contentsOf: s.unicodeScalars)
            raw.removeAll(keepingCapacity: true)
        }
        while true {
            guard pos < bytes.count else { throw error("unterminated string") }
            let c = bytes[pos]
            if c == UInt8(ascii: "\"") { pos += 1; try flush(); return String(scalars) }
            if c != UInt8(ascii: "\\") { raw.append(c); pos += 1; continue }
            try flush()
            pos += 1
            guard pos < bytes.count else { throw error("bad escape") }
            let e = bytes[pos]; pos += 1
            switch e {
            case UInt8(ascii: "\""): scalars.append("\"")
            case UInt8(ascii: "\\"): scalars.append("\\")
            case UInt8(ascii: "/"): scalars.append("/")
            case UInt8(ascii: "b"): scalars.append("\u{08}")
            case UInt8(ascii: "f"): scalars.append("\u{0C}")
            case UInt8(ascii: "n"): scalars.append("\n")
            case UInt8(ascii: "r"): scalars.append("\r")
            case UInt8(ascii: "t"): scalars.append("\t")
            case UInt8(ascii: "u"):
                var code = try hex4()
                if (0xD800...0xDBFF).contains(code), pos + 1 < bytes.count,
                   bytes[pos] == UInt8(ascii: "\\"), bytes[pos + 1] == UInt8(ascii: "u") {
                    pos += 2
                    let low = try hex4()
                    guard (0xDC00...0xDFFF).contains(low) else { throw error("bad surrogate pair") }
                    code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                }
                guard let s = Unicode.Scalar(code) else { throw error("invalid code point") }
                scalars.append(s)
            default: throw error("bad escape")
            }
        }
    }

    mutating func hex4() throws -> UInt32 {
        guard pos + 4 <= bytes.count, let s = String(bytes: bytes[pos..<pos + 4], encoding: .ascii),
              let v = UInt32(s, radix: 16) else { throw error("bad \\u escape") }
        pos += 4
        return v
    }
}
