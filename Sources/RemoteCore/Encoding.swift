import Foundation

struct DecodingFailure: Error {}

/// A value in OPACK, Apple's compact binary serialization format.
public enum Opack: Equatable {
    case null
    case bool(Bool)
    case int(UInt64)
    case double(Double)
    case string(String)
    case data(Data)
    case array([Opack])
    case dict([(Opack, Opack)])

    public static func == (a: Opack, b: Opack) -> Bool { a.encoded() == b.encoded() }

    public subscript(key: String) -> Opack? {
        guard case .dict(let pairs) = self else { return nil }
        return pairs.first { if case .string(key) = $0.0 { true } else { false } }?.1
    }

    public var intValue: UInt64? { if case .int(let v) = self { v } else { nil } }
    public var stringValue: String? { if case .string(let v) = self { v } else { nil } }
    public var dataValue: Data? { if case .data(let v) = self { v } else { nil } }
    public var doubleValue: Double? {
        switch self {
        case .double(let v): v
        case .int(let v): Double(v)
        default: nil
        }
    }

    // MARK: Encoding

    public func encoded() -> Data {
        switch self {
        case .null: return Data([0x04])
        case .bool(let v): return Data([v ? 0x01 : 0x02])
        case .int(let v):
            if v < 0x28 { return Data([UInt8(v) + 8]) }
            if v <= 0xFF { return Data([0x30]) + Self.littleEndian(v, 1) }
            if v <= 0xFFFF { return Data([0x31]) + Self.littleEndian(v, 2) }
            if v <= 0xFFFF_FFFF { return Data([0x32]) + Self.littleEndian(v, 4) }
            return Data([0x33]) + Self.littleEndian(v, 8)
        case .double(let v): return Data([0x36]) + Self.littleEndian(v.bitPattern, 8)
        case .string(let v):
            let utf8 = Data(v.utf8)
            if utf8.count <= 0x20 { return Data([0x40 + UInt8(utf8.count)]) + utf8 }
            let size = utf8.count <= 0xFF ? 1 : utf8.count <= 0xFFFF ? 2 : 4
            return Data([0x60 + UInt8(size)]) + Self.littleEndian(UInt64(utf8.count), size) + utf8
        case .data(let v):
            if v.count <= 0x20 { return Data([0x70 + UInt8(v.count)]) + v }
            let (tag, size): (UInt8, Int) = v.count <= 0xFF ? (0x91, 1) : v.count <= 0xFFFF ? (0x92, 2) : (0x93, 4)
            return Data([tag]) + Self.littleEndian(UInt64(v.count), size) + v
        case .array(let v):
            let body = v.reduce(Data()) { $0 + $1.encoded() }
            return Data([0xD0 + UInt8(min(v.count, 15))]) + body + (v.count >= 15 ? Data([0x03]) : Data())
        case .dict(let v):
            let body = v.reduce(Data()) { $0 + $1.0.encoded() + $1.1.encoded() }
            return Data([0xE0 + UInt8(min(v.count, 15))]) + body + (v.count >= 15 ? Data([0x03]) : Data())
        }
    }

    private static func littleEndian(_ value: UInt64, _ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * $0)) })
    }

    // MARK: Decoding

    public init(decoding data: Data) throws {
        var decoder = Decoder(bytes: [UInt8](data))
        self = try decoder.value()
    }

    private struct Decoder {
        let bytes: [UInt8]
        var position = 0
        var depth = 0
        /// Earlier values that later ones may refer back to by index.
        var seen: [Opack] = []
        var seenKeys: Set<Data> = []

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, count <= bytes.count - position else { throw DecodingFailure() }
            defer { position += count }
            return bytes[position..<position + count]
        }

        mutating func integer(_ size: Int) throws -> UInt64 {
            try take(size).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func length(_ size: Int) throws -> Int {
            guard let n = Int(exactly: try integer(size)) else { throw DecodingFailure() }
            return n
        }

        mutating func remember(_ value: Opack) -> Opack {
            if seenKeys.insert(value.encoded()).inserted { seen.append(value) }
            return value
        }

        func lookUp(_ index: Int) throws -> Opack {
            guard seen.indices.contains(index) else { throw DecodingFailure() }
            return seen[index]
        }

        mutating func string(_ count: Int) throws -> Opack {
            .string(String(decoding: try take(count), as: UTF8.self))
        }

        mutating func value() throws -> Opack {
            depth += 1
            defer { depth -= 1 }
            guard depth < 64 else { throw DecodingFailure() }
            let tag = try take(1).first!
            switch tag {
            case 0x01: return .bool(true)
            case 0x02: return .bool(false)
            case 0x04: return .null
            case 0x05: return remember(.data(Data(try take(16)))) // UUID
            case 0x06: return remember(.int(try integer(8))) // absolute time
            case 0x08...0x2F: return .int(UInt64(tag - 8))
            case 0x30...0x33: return remember(.int(try integer(1 << Int(tag & 0xF))))
            case 0x35: return remember(.double(Double(Float(bitPattern: UInt32(try integer(4))))))
            case 0x36: return remember(.double(Double(bitPattern: try integer(8))))
            case 0x40: return .string("")
            case 0x41...0x60: return remember(try string(Int(tag - 0x40)))
            case 0x61...0x64: return remember(try string(try length(Int(tag & 0xF))))
            case 0x70: return .data(Data())
            case 0x71...0x90: return remember(.data(Data(try take(Int(tag - 0x70)))))
            case 0x91...0x94: return remember(.data(Data(try take(try length(1 << Int(tag - 0x91))))))
            case 0xA0...0xC0: return try lookUp(Int(tag - 0xA0))
            case 0xC1...0xC4: return try lookUp(try length(Int(tag - 0xC0)))
            case 0xD0...0xDF:
                var items: [Opack] = []
                while try hasNext(tag & 0xF, items.count) { items.append(try value()) }
                return .array(items)
            case 0xE0...0xEF:
                var pairs: [(Opack, Opack)] = []
                while try hasNext(tag & 0xF, pairs.count) { pairs.append((try value(), try value())) }
                return .dict(pairs)
            default: throw DecodingFailure()
            }
        }

        /// Collections hold up to 14 items by count; 15 means "until a 0x03 terminator".
        mutating func hasNext(_ count: UInt8, _ read: Int) throws -> Bool {
            guard count == 0xF else { return read < Int(count) }
            guard position < bytes.count else { throw DecodingFailure() }
            if bytes[position] == 0x03 {
                position += 1
                return false
            }
            return true
        }
    }
}

extension Opack: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: UInt64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(arrayLiteral elements: Opack...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (Opack, Opack)...) { self = .dict(elements) }
}

/// Tag-length-value encoding used by the HomeKit-style pairing messages.
enum TLV {
    enum Tag: UInt8 {
        case method = 0x00, identifier = 0x01, salt = 0x02, publicKey = 0x03, proof = 0x04
        case encryptedData = 0x05, sequence = 0x06, error = 0x07, signature = 0x0A, name = 0x11
    }

    static func encode(_ items: [(Tag, Data)]) -> Data {
        var out = Data()
        for (tag, value) in items {
            var rest = value[...]
            repeat {
                let chunk = rest.prefix(255)
                out += [tag.rawValue, UInt8(chunk.count)] + chunk
                rest = rest.dropFirst(255)
            } while !rest.isEmpty
        }
        return out
    }

    static func decode(_ data: Data) throws -> [Tag: Data] {
        let bytes = [UInt8](data)
        var out: [Tag: Data] = [:]
        var i = 0
        while i < bytes.count {
            guard i + 1 < bytes.count, i + 2 + Int(bytes[i + 1]) <= bytes.count else { throw DecodingFailure() }
            let end = i + 2 + Int(bytes[i + 1])
            if let tag = Tag(rawValue: bytes[i]) { out[tag, default: Data()] += bytes[i + 2..<end] }
            i = end
        }
        return out
    }
}
