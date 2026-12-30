import Foundation
import MCP

/// Parse an integer tool argument that may arrive as a JSON integer,
/// finite floating-point number, or numeric string.
func intArgument(_ arguments: [String: MCP.Value]?, _ key: String) -> Int? {
    guard let value = arguments?[key] else { return nil }
    switch value {
    case .int(let intValue):
        return intValue
    case .double(let doubleValue):
        guard doubleValue.isFinite else { return nil }
        if let exact = Int(exactly: doubleValue) {
            return exact
        }
        guard doubleValue >= Double(Int.min), doubleValue < Double(Int.max) else {
            return nil
        }
        return Int(doubleValue)
    case .string(let stringValue):
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let intValue = Int(trimmed) {
            return intValue
        }
        if let doubleValue = Double(trimmed),
           doubleValue.isFinite,
           let exact = Int(exactly: doubleValue) {
            return exact
        }
        return nil
    default:
        return nil
    }
}

/// Parse a floating-point tool argument that may arrive as a JSON double,
/// integer, or numeric string.
func doubleArgument(_ arguments: [String: MCP.Value]?, _ key: String) -> Double? {
    guard let value = arguments?[key] else { return nil }
    switch value {
    case .double(let doubleValue):
        return doubleValue.isFinite ? doubleValue : nil
    case .int(let intValue):
        return Double(intValue)
    case .string(let stringValue):
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let doubleValue = Double(trimmed), doubleValue.isFinite else {
            return nil
        }
        return doubleValue
    default:
        return nil
    }
}

/// Write a diagnostic line to stderr without contaminating the MCP stdio stdout wire.
func writeToStandardError(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}
