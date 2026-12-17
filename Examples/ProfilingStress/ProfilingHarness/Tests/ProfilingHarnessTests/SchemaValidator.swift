//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation

/// Checks a decoded JSON value against the subset of JSON Schema that report-schema.json uses: `type`,
/// `properties`, `required`, `additionalProperties` (false or a schema), `items`, `enum` and `const`.
/// Returns one message per mismatch, with its path.
enum SchemaValidator {
    static func validate(_ value: Any, against schema: [String: Any], path: String = "$") -> [String] {
        var problems: [String] = []
        if let constant = schema["const"], !(constant as AnyObject).isEqual(value) {
            problems.append("\(path): expected \(constant), got \(value)")
        }
        if let cases = schema["enum"] as? [String], let text = value as? String, !cases.contains(text) {
            problems.append("\(path): '\(text)' is not one of \(cases)")
        }
        guard let type = schema["type"] as? String else { return problems }
        switch type {
        case "object":
            guard let object = value as? [String: Any] else { return problems + ["\(path): expected an object"] }
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            for key in schema["required"] as? [String] ?? [] where object[key] == nil {
                problems.append("\(path): missing required '\(key)'")
            }
            for (key, child) in object {
                if let childSchema = properties[key] {
                    problems += validate(child, against: childSchema, path: "\(path).\(key)")
                } else if let additional = schema["additionalProperties"] as? [String: Any] {
                    problems += validate(child, against: additional, path: "\(path).\(key)")
                } else if (schema["additionalProperties"] as? Bool) == false {
                    problems.append("\(path): unexpected property '\(key)'")
                }
            }
        case "array":
            guard let array = value as? [Any] else { return problems + ["\(path): expected an array"] }
            if let items = schema["items"] as? [String: Any] {
                for (index, item) in array.enumerated() { problems += validate(item, against: items, path: "\(path)[\(index)]") }
            }
        case "string":
            if !(value is String) { problems.append("\(path): expected a string") }
        case "boolean":
            if !isBool(value) { problems.append("\(path): expected a boolean") }
        case "integer":
            guard let number = value as? NSNumber, !isBool(value), number.doubleValue == number.doubleValue.rounded() else {
                return problems + ["\(path): expected an integer"]
            }
        case "number":
            if !(value is NSNumber) || isBool(value) { problems.append("\(path): expected a number") }
        default:
            problems.append("\(path): unknown schema type \(type)")
        }
        return problems
    }

    private static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// The committed report-schema.json, read from the source tree (simulators can read the host's files).
    static func committedSchemaText(file: StaticString = #filePath) throws -> String {
        let url = URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()  // .../ProfilingHarness/Tests/ProfilingHarnessTests
            .deletingLastPathComponent()  // .../ProfilingHarness/Tests
            .deletingLastPathComponent()  // .../ProfilingHarness
            .deletingLastPathComponent()  // Examples/ProfilingStress
            .appendingPathComponent("report-schema.json")
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func committedSchema() throws -> [String: Any] {
        let data = Data(try committedSchemaText().utf8)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}
