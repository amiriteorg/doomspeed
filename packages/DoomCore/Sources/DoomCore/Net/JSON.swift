import Foundation

/// A parsed JSON value that can be read without unwrapping every level.
///
/// Immutable after parsing: `JSONSerialization` returns immutable containers unless asked otherwise.
public struct JSON: @unchecked Sendable {
    let raw: Any?

    public init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }

    public init?(data: Data) {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return nil }
        self.init(raw)
    }

    public subscript(key: String) -> JSON { JSON((raw as? [String: Any])?[key]) }
    public subscript(index: Int) -> JSON {
        guard let array = raw as? [Any], array.indices.contains(index) else { return JSON(nil) }
        return JSON(array[index])
    }

    public var exists: Bool { raw != nil }
    public var string: String? { raw as? String }
    public var int: Int? { (raw as? NSNumber)?.intValue }
    public var double: Double? { (raw as? NSNumber)?.doubleValue }
    public var bool: Bool? { raw as? Bool }
    public var array: [JSON] { (raw as? [Any])?.map(JSON.init) ?? [] }
    public var keys: [String] { (raw as? [String: Any]).map { Array($0.keys) } ?? [] }

    /// Compact text, for showing arguments of tools this app doesn't know.
    public var text: String {
        guard let raw else { return "" }
        if let string = raw as? String { return string }
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
        return (try? JSONSerialization.data(withJSONObject: raw, options: options)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
