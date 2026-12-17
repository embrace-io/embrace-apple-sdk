//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

#if !os(watchOS)
    import Foundation

    /// A string enum the schema lists the cases of.
    public protocol SchemaEnum {
        static var schemaCases: [String] { get }
    }

    extension SchemaEnum where Self: CaseIterable & RawRepresentable, RawValue == String {
        public static var schemaCases: [String] { allCases.map(\.rawValue) }
    }

    /// A `[String: Value]` the schema describes as an object of arbitrary keys.
    protocol SchemaStringKeyedMap {
        var schemaSampleValue: Encodable? { get }
    }

    extension Dictionary: SchemaStringKeyedMap where Key == String {
        var schemaSampleValue: Encodable? {
            keys.sorted().first.flatMap { self[$0] as? Encodable }
        }
    }

    /// Generates `report-schema.json` (JSON Schema, draft 2020-12) from the Codable report types.
    ///
    /// It encodes ``HarnessReport/example`` through an encoder that records shapes instead of values: each
    /// struct becomes an object whose required properties are the ones its synthesized `encode(to:)` writes
    /// with `encode`, and whose optional ones are those it writes with `encodeIfPresent`; `[String: T]`
    /// becomes an object of arbitrary keys; arrays take their first element's schema; ``SchemaEnum`` types
    /// list their cases. So the schema follows the Swift types with nothing to keep in step by hand, as long
    /// as the example fills every field.
    public enum ReportSchema {
        /// The schema, pretty-printed with sorted keys and a trailing newline: the committed file's exact text.
        public static func json() throws -> String {
            var root = try schema(of: HarnessReport.example).jsonValue()
            guard case var .object(fields) = root else { throw SchemaError.notAnObject }
            if case var .object(properties)? = fields["properties"] {
                properties["schemaVersion"] = .object(["type": .string("integer"), "const": .integer(HarnessReport.currentSchemaVersion)])
                fields["properties"] = .object(properties)
            }
            fields["$schema"] = .string("https://json-schema.org/draft/2020-12/schema")
            fields["$id"] = .string("https://github.com/embrace-io/embrace-apple-sdk/Examples/ProfilingStress/report-schema.json")
            fields["title"] = .string("ProfilingHarness report")
            fields["$comment"] = .string(
                "Generated from Examples/ProfilingStress/ProfilingHarness/Sources/ProfilingHarness/Report.swift by `swift run profharness-schema`. Do not edit.")
            root = .object(fields)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(root)
            return String(decoding: data, as: UTF8.self) + "\n"
        }

        enum SchemaError: Error {
            case notAnObject
        }

        static func schema(of value: Encodable) throws -> SchemaNode {
            if let map = value as? SchemaStringKeyedMap {
                return .map(try map.schemaSampleValue.map { try schema(of: $0) })
            }
            if let enumType = type(of: value) as? SchemaEnum.Type {
                return .string(cases: enumType.schemaCases)
            }
            let box = SchemaBox()
            try value.encode(to: SchemaEncoder(box: box))
            return box.node ?? .any
        }
    }

    indirect enum SchemaNode {
        case object(properties: [String: SchemaNode], required: Set<String>)
        case map(SchemaNode?)
        case array(SchemaNode?)
        case string(cases: [String]?)
        case integer
        case number
        case boolean
        case any

        func jsonValue() -> JSONValue {
            switch self {
            case let .object(properties, required):
                return .object([
                    "type": .string("object"),
                    "properties": .object(properties.mapValues { $0.jsonValue() }),
                    "required": .array(required.sorted().map { .string($0) }),
                    "additionalProperties": .bool(false)
                ])
            case let .map(value):
                return .object(["type": .string("object"), "additionalProperties": value?.jsonValue() ?? .object([:])])
            case let .array(items):
                return .object(["type": .string("array"), "items": items?.jsonValue() ?? .object([:])])
            case let .string(cases):
                var fields: [String: JSONValue] = ["type": .string("string")]
                if let cases { fields["enum"] = .array(cases.map { .string($0) }) }
                return .object(fields)
            case .integer:
                return .object(["type": .string("integer")])
            case .number:
                return .object(["type": .string("number")])
            case .boolean:
                return .object(["type": .string("boolean")])
            case .any:
                return .object([:])
            }
        }
    }

    /// The JSON the schema is written as.
    enum JSONValue: Encodable {
        case object([String: JSONValue])
        case array([JSONValue])
        case string(String)
        case integer(Int)
        case bool(Bool)

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .object(value): try container.encode(value)
            case let .array(value): try container.encode(value)
            case let .string(value): try container.encode(value)
            case let .integer(value): try container.encode(value)
            case let .bool(value): try container.encode(value)
            }
        }
    }

    final class SchemaBox {
        var node: SchemaNode?
    }

    /// An Encoder that records the shape of what it is given.
    struct SchemaEncoder: Encoder {
        let box: SchemaBox
        var codingPath: [CodingKey] = []
        var userInfo: [CodingUserInfoKey: Any] = [:]

        func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
            if box.node == nil { box.node = .object(properties: [:], required: []) }
            return KeyedEncodingContainer(KeyedSchemaContainer<Key>(box: box, codingPath: codingPath))
        }

        func unkeyedContainer() -> UnkeyedEncodingContainer {
            box.node = .array(nil)
            return UnkeyedSchemaContainer(box: box, codingPath: codingPath)
        }

        func singleValueContainer() -> SingleValueEncodingContainer {
            SingleSchemaContainer(box: box, codingPath: codingPath)
        }
    }

    private func primitiveNode(_ type: Any.Type) -> SchemaNode? {
        switch type {
        case is Bool.Type: return .boolean
        case is String.Type: return .string(cases: nil)
        case is Double.Type, is Float.Type: return .number
        case is Int.Type, is Int8.Type, is Int16.Type, is Int32.Type, is Int64.Type,
            is UInt.Type, is UInt8.Type, is UInt16.Type, is UInt32.Type, is UInt64.Type:
            return .integer
        default: return nil
        }
    }

    private func node(for value: Encodable) throws -> SchemaNode {
        if let primitive = primitiveNode(type(of: value)) { return primitive }
        return try ReportSchema.schema(of: value)
    }

    struct KeyedSchemaContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
        let box: SchemaBox
        var codingPath: [CodingKey]

        private func set(_ key: Key, _ child: SchemaNode, required: Bool) {
            guard case .object(var properties, var requiredKeys) = box.node else { return }
            properties[key.stringValue] = child
            if required { requiredKeys.insert(key.stringValue) } else { requiredKeys.remove(key.stringValue) }
            box.node = .object(properties: properties, required: requiredKeys)
        }

        mutating func encodeNil(forKey key: Key) throws { set(key, .any, required: false) }
        mutating func encode(_ value: Bool, forKey key: Key) throws { set(key, .boolean, required: true) }
        mutating func encode(_ value: String, forKey key: Key) throws { set(key, .string(cases: nil), required: true) }
        mutating func encode(_ value: Double, forKey key: Key) throws { set(key, .number, required: true) }
        mutating func encode(_ value: Float, forKey key: Key) throws { set(key, .number, required: true) }
        mutating func encode(_ value: Int, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: Int8, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: Int16, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: Int32, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: Int64, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: UInt, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: UInt8, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: UInt16, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: UInt32, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode(_ value: UInt64, forKey key: Key) throws { set(key, .integer, required: true) }
        mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { set(key, try node(for: value), required: true) }

        // Synthesized Codable writes optionals through these, which is how the schema knows a field is optional.
        mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { set(key, .boolean, required: false) }
        mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws { set(key, .string(cases: nil), required: false) }
        mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws { set(key, .number, required: false) }
        mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws { set(key, .number, required: false) }
        mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { set(key, .integer, required: false) }
        mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws {
            set(key, try value.map { try node(for: $0) } ?? .any, required: false)
        }

        mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
            let child = SchemaBox()
            child.node = .object(properties: [:], required: [])
            set(key, .any, required: true)
            return KeyedEncodingContainer(KeyedSchemaContainer<NestedKey>(box: child, codingPath: codingPath + [key]))
        }

        mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
            set(key, .array(nil), required: true)
            return UnkeyedSchemaContainer(box: SchemaBox(), codingPath: codingPath + [key])
        }

        mutating func superEncoder() -> Encoder { SchemaEncoder(box: SchemaBox(), codingPath: codingPath) }
        mutating func superEncoder(forKey key: Key) -> Encoder { SchemaEncoder(box: SchemaBox(), codingPath: codingPath + [key]) }
    }

    struct UnkeyedSchemaContainer: UnkeyedEncodingContainer {
        let box: SchemaBox
        var codingPath: [CodingKey]
        var count = 0

        private mutating func add(_ child: SchemaNode) {
            if count == 0 { box.node = .array(child) }
            count += 1
        }

        mutating func encodeNil() throws { add(.any) }
        mutating func encode(_ value: Bool) throws { add(.boolean) }
        mutating func encode(_ value: String) throws { add(.string(cases: nil)) }
        mutating func encode(_ value: Double) throws { add(.number) }
        mutating func encode(_ value: Float) throws { add(.number) }
        mutating func encode(_ value: Int) throws { add(.integer) }
        mutating func encode(_ value: Int8) throws { add(.integer) }
        mutating func encode(_ value: Int16) throws { add(.integer) }
        mutating func encode(_ value: Int32) throws { add(.integer) }
        mutating func encode(_ value: Int64) throws { add(.integer) }
        mutating func encode(_ value: UInt) throws { add(.integer) }
        mutating func encode(_ value: UInt8) throws { add(.integer) }
        mutating func encode(_ value: UInt16) throws { add(.integer) }
        mutating func encode(_ value: UInt32) throws { add(.integer) }
        mutating func encode(_ value: UInt64) throws { add(.integer) }
        mutating func encode<T: Encodable>(_ value: T) throws { add(try node(for: value)) }

        mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
            add(.any)
            let child = SchemaBox()
            child.node = .object(properties: [:], required: [])
            return KeyedEncodingContainer(KeyedSchemaContainer<NestedKey>(box: child, codingPath: codingPath))
        }

        mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
            add(.array(nil))
            return UnkeyedSchemaContainer(box: SchemaBox(), codingPath: codingPath)
        }

        mutating func superEncoder() -> Encoder { SchemaEncoder(box: SchemaBox(), codingPath: codingPath) }
    }

    struct SingleSchemaContainer: SingleValueEncodingContainer {
        let box: SchemaBox
        var codingPath: [CodingKey]

        mutating func encodeNil() throws { box.node = .any }
        mutating func encode(_ value: Bool) throws { box.node = .boolean }
        mutating func encode(_ value: String) throws { box.node = .string(cases: nil) }
        mutating func encode(_ value: Double) throws { box.node = .number }
        mutating func encode(_ value: Float) throws { box.node = .number }
        mutating func encode(_ value: Int) throws { box.node = .integer }
        mutating func encode(_ value: Int8) throws { box.node = .integer }
        mutating func encode(_ value: Int16) throws { box.node = .integer }
        mutating func encode(_ value: Int32) throws { box.node = .integer }
        mutating func encode(_ value: Int64) throws { box.node = .integer }
        mutating func encode(_ value: UInt) throws { box.node = .integer }
        mutating func encode(_ value: UInt8) throws { box.node = .integer }
        mutating func encode(_ value: UInt16) throws { box.node = .integer }
        mutating func encode(_ value: UInt32) throws { box.node = .integer }
        mutating func encode(_ value: UInt64) throws { box.node = .integer }
        mutating func encode<T: Encodable>(_ value: T) throws { box.node = try node(for: value) }
    }
#endif
