import Foundation

/// RFC 3339 timestamps from the server, with or without fractional seconds.
enum RFC3339 {
    private static let plain = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static func parse(_ value: String) -> Date? {
        if let date = try? fractional.parse(value) { return date }
        return try? plain.parse(value)
    }

    static func format(_ date: Date) -> String {
        plain.format(date)
    }
}

public enum JSONCoding {
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = RFC3339.parse(raw) else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "无法解析时间：\(raw)")
            }
            return date
        }
        return decoder
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(RFC3339.format(date))
        }
        return encoder
    }
}

/// A PATCH field: `.unchanged` is omitted from the body, `.set(nil)` sends JSON null.
public enum PatchField<Value: Encodable & Sendable & Equatable>: Sendable, Equatable {
    case unchanged
    case set(Value)

    public var isSet: Bool {
        if case .set = self { return true }
        return false
    }
}

extension KeyedEncodingContainer {
    mutating func encode<V>(_ field: PatchField<V>, forKey key: Key) throws {
        if case .set(let value) = field {
            try encode(value, forKey: key)
        }
    }

    mutating func encode<V>(_ field: PatchField<V?>, forKey key: Key) throws {
        if case .set(let value) = field {
            if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
        }
    }
}

/// Arbitrary JSON, used for job `result` whose shape depends on job type.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let v = try? container.decode(Bool.self) { self = .bool(v) }
        else if let v = try? container.decode(Double.self) { self = .number(v) }
        else if let v = try? container.decode(String.self) { self = .string(v) }
        else if let v = try? container.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public var intValue: Int? {
        if case .number(let v) = self { return Int(exactly: v) }
        return nil
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }
}
