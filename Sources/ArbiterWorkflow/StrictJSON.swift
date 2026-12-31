import Foundation

/// Decodes UTF-8 JSON with unique member names in every object.
public enum StrictJSON {
    public static let maximumDepth = 128

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard String(data: data, encoding: .utf8) != nil else { throw Issue.invalidUTF8 }
        var scanner = Scanner(bytes: Array(data))
        try scanner.value(depth: 0)
        scanner.skipWhitespace()
        guard scanner.position == scanner.bytes.count else { throw scanner.syntaxError }
        return try JSONDecoder().decode(type, from: data)
    }

    public enum Issue: LocalizedError, Equatable, Sendable {
        case invalidUTF8
        case syntax(offset: Int)
        case duplicateMember(offset: Int)
        case nestingLimit

        public var errorDescription: String? {
            switch self {
            case .invalidUTF8: return "Expected UTF-8 JSON."
            case .syntax(let offset): return "Invalid JSON at byte \(offset)."
            case .duplicateMember(let offset): return "Duplicate JSON object key at byte \(offset)."
            case .nestingLimit: return "JSON nesting exceeds \(StrictJSON.maximumDepth) levels."
            }
        }
    }

    private struct Scanner {
        let bytes: [UInt8]
        var position = 0

        var next: UInt8? { position < bytes.count ? bytes[position] : nil }
        var syntaxError: Issue { .syntax(offset: position) }

        mutating func skipWhitespace() {
            while let next, next == 32 || next == 9 || next == 10 || next == 13 {
                position += 1
            }
        }

        mutating func take(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            position += 1
            return true
        }

        mutating func value(depth: Int) throws {
            skipWhitespace()
            guard let byte = next else { throw syntaxError }
            switch byte {
            case 123, 91:
                guard depth < StrictJSON.maximumDepth else { throw Issue.nestingLimit }
                if take(123) { try object(depth: depth + 1) }
                else {
                    position += 1
                    try array(depth: depth + 1)
                }
            case 34: _ = try string()
            case 116: try literal("true")
            case 102: try literal("false")
            case 110: try literal("null")
            case 45, 48...57: try number()
            default: throw syntaxError
            }
        }

        mutating func object(depth: Int) throws {
            var keys = Set<String>()
            skipWhitespace()
            if take(125) { return }
            repeat {
                skipWhitespace()
                let start = position
                let token = try string()
                let key: String
                if token.escaped {
                    do {
                        key = try JSONDecoder().decode(String.self, from: Data(bytes[token.range]))
                    } catch { throw Issue.syntax(offset: start) }
                } else {
                    key = String(decoding: bytes[(start + 1)..<(position - 1)], as: UTF8.self)
                }
                guard keys.insert(key).inserted else { throw Issue.duplicateMember(offset: start) }
                skipWhitespace()
                guard take(58) else { throw syntaxError }
                try value(depth: depth)
                skipWhitespace()
            } while take(44)
            guard take(125) else { throw syntaxError }
        }

        mutating func array(depth: Int) throws {
            skipWhitespace()
            if take(93) { return }
            repeat {
                try value(depth: depth)
                skipWhitespace()
            } while take(44)
            guard take(93) else { throw syntaxError }
        }

        mutating func string() throws -> (range: Range<Int>, escaped: Bool) {
            let start = position
            guard take(34) else { throw syntaxError }
            var escaped = false
            while let byte = next {
                position += 1
                if byte == 34 { return (start..<position, escaped) }
                if byte < 32 { throw Issue.syntax(offset: position - 1) }
                if byte == 92 {
                    escaped = true
                    switch next {
                    case 34, 47, 92, 98, 102, 110, 114, 116:
                        position += 1
                    case 117:
                        position += 1
                        let scalar = try codeUnit()
                        if (0xD800...0xDBFF).contains(scalar) {
                            guard take(92), take(117), (0xDC00...0xDFFF).contains(try codeUnit()) else {
                                throw syntaxError
                            }
                        } else if (0xDC00...0xDFFF).contains(scalar) {
                            throw syntaxError
                        }
                    default: throw syntaxError
                    }
                }
            }
            throw syntaxError
        }

        mutating func codeUnit() throws -> Int {
            var result = 0
            for _ in 0..<4 {
                guard let byte = next else { throw syntaxError }
                let digit: UInt8
                switch byte {
                case 48...57: digit = byte - 48
                case 65...70: digit = byte - 55
                case 97...102: digit = byte - 87
                default: throw syntaxError
                }
                result = result * 16 + Int(digit)
                position += 1
            }
            return result
        }

        mutating func literal(_ text: String) throws {
            for byte in text.utf8 {
                guard take(byte) else { throw syntaxError }
            }
        }

        mutating func digits() throws {
            let start = position
            while let byte = next, (48...57).contains(byte) { position += 1 }
            guard position > start else { throw syntaxError }
        }

        mutating func number() throws {
            _ = take(45)
            if !take(48) { try digits() }
            if take(46) { try digits() }
            if take(69) || take(101) {
                if !take(43) { _ = take(45) }
                try digits()
            }
        }
    }
}
