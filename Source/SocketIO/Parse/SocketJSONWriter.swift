//
//  SocketJSONWriter.swift
//  Socket.IO-Client-Swift
//

import Foundation
import CoreFoundation

/// Writes a normalized payload (see `SocketEmitNormalizer`) as JSON, and turns
/// `Data` into attachment placeholders on the way.
///
/// The output is byte for byte what `JSONSerialization` with `.sortedKeys`
/// produces (only keys that mix accented letters may sort differently). That call needs a validity check, a bridged copy of the graph and
/// a separate pass to pull the attachments out, and it recurses: a payload far
/// below the nesting limit overflowed the stack of a dispatch worker thread.
/// This writes in one pass and keeps its stack on the heap.
internal struct SocketJSONWriter {
    private(set) var output = [UInt8]()
    private(set) var attachments = [Data]()

    private enum Container {
        case array([Any])
        case object([(key: String, value: Any)])
    }
    private struct Frame {
        let container: Container
        let count: Int
        var next = 0
    }

    /// - parameter value: Only `String`, `NSNumber`, `NSNull`, `Data`, `[Any]`
    ///   and `[String: Any]`, with finite numbers.
    mutating func write(_ value: Any) throws {
        var stack = [Frame]()
        if let frame = try begin(value) { stack.append(frame) }

        while let top = stack.indices.last {
            let position = stack[top].next
            guard position < stack[top].count else {
                if case .array = stack[top].container { output.append(UInt8(ascii: "]")) }
                else { output.append(UInt8(ascii: "}")) }
                stack.removeLast()
                continue
            }
            stack[top].next = position + 1
            if position > 0 { output.append(UInt8(ascii: ",")) }

            let child: Any
            switch stack[top].container {
            case .array(let items):
                child = items[position]
            case .object(let entries):
                write(entries[position].key)
                output.append(UInt8(ascii: ":"))
                child = entries[position].value
            }
            if let frame = try begin(child) { stack.append(frame) }
        }
    }

    /// Writes a scalar, or opens a container and returns what is left to do.
    private mutating func begin(_ value: Any) throws -> Frame? {
        switch value {
        case let text as String:
            write(text)
        case let number as NSNumber:
            write(number)
        case let items as [Any]:
            output.append(UInt8(ascii: "["))
            return Frame(container: .array(items), count: items.count)
        case let object as [String: Any]:
            output.append(UInt8(ascii: "{"))
            return Frame(container: .object(Self.sorted(object)), count: object.count)
        case is NSNull:
            output.append(contentsOf: "null".utf8)
        case let data as Data:
            output.append(contentsOf: "{\"_placeholder\":true,\"num\":".utf8)
            output.append(contentsOf: String(attachments.count).utf8)
            output.append(UInt8(ascii: "}"))
            attachments.append(data)
        default:
            throw SocketPacketError.unserializablePayload(String(describing: Swift.type(of: value)))
        }
        return nil
    }

    // MARK: Scalars

    private mutating func write(_ text: String) {
        output.append(UInt8(ascii: "\""))
        var text = text
        text.withUTF8 { bytes in
            var clean = 0
            for index in bytes.indices {
                let byte = bytes[index]
                guard byte < 0x20 || byte == 0x22 || byte == 0x5C || byte == 0x2F else { continue }
                output.append(contentsOf: bytes[clean..<index])
                clean = index + 1
                output.append(UInt8(ascii: "\\"))
                switch byte {
                case 8: output.append(UInt8(ascii: "b"))
                case 9: output.append(UInt8(ascii: "t"))
                case 10: output.append(UInt8(ascii: "n"))
                case 12: output.append(UInt8(ascii: "f"))
                case 13: output.append(UInt8(ascii: "r"))
                case 0..<0x20:
                    output.append(contentsOf: byte < 0x10 ? "u000".utf8 : "u001".utf8)
                    let digit = byte & 0xF
                    output.append(digit < 10 ? 48 + digit : 87 + digit)
                default: output.append(byte)
                }
            }
            output.append(contentsOf: bytes[clean...])
        }
        output.append(UInt8(ascii: "\""))
    }

    private mutating func write(_ number: NSNumber) {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            output.append(contentsOf: number.boolValue ? "true".utf8 : "false".utf8)
        } else if let integer = Self.integer(number) {
            output.append(contentsOf: String(integer).utf8)
        } else if !CFNumberIsFloatType(number) || number is NSDecimalNumber {
            output.append(contentsOf: number.stringValue.utf8)
        } else {
            let double = number.doubleValue
            if double.magnitude < 1e15, double.rounded(.towardZero) == double, !(double == 0 && double.sign == .minus) {
                output.append(contentsOf: String(Int64(double)).utf8)
            } else {
                output.append(contentsOf: Self.seventeenDigits(double))
            }
        }
    }

    /// The value of a number that is stored as a signed integer.
    static func integer(_ number: NSNumber) -> Int64? {
        // "c", "s", "i", "l" and "q" are signed; an unsigned value beyond
        // Int64.max is stored as "Q".
        switch UInt8(bitPattern: number.objCType.pointee) {
        case 99, 115, 105, 108, 113: return number.int64Value
        default: return nil
        }
    }

    /// `%.17g`, which always round-trips.
    private static func seventeenDigits(_ value: Double) -> [UInt8] {
        let digits = withVaList([value]) { arguments in
            [UInt8](unsafeUninitializedCapacity: 40) { buffer, count in
                count = buffer.withMemoryRebound(to: CChar.self) {
                    Int(vsnprintf($0.baseAddress, $0.count, "%.17g", arguments))
                }
            }
        }
        // `printf` follows the C locale of the app, which may have set one with
        // another decimal separator. That is the only part JSON does not know.
        guard let start = digits.firstIndex(where: { !isNumberByte($0) }) else { return digits }
        return digits[..<start] + [UInt8(ascii: ".")] + digits[start...].drop { !isNumberByte($0) }
    }

    private static func isNumberByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"),
             UInt8(ascii: "+"), UInt8(ascii: "e"): return true
        default: return false
        }
    }

    // MARK: Key order

    /// JS writes keys in insertion order, which a Swift `Dictionary` does not
    /// have. The order of `JSONSerialization` is at least reproducible.
    private static func sorted(_ object: [String: Any]) -> [(key: String, value: Any)] {
        guard object.count > 1 else { return Array(object) }
        return object.sorted { precedes($0.key, $1.key) }
    }

    private static let sortLocale = Locale(identifier: "")

    static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        if let order = letterOrder(lhs, rhs) { return order }
        let left = lhs as NSString
        return left.compare(rhs, options: [.caseInsensitive, .numeric, .forcedOrdering],
                            range: NSRange(location: 0, length: left.length), locale: sortLocale) == .orderedAscending
    }

    /// Decides keys that differ within their leading ASCII letters, where the
    /// locale-aware comparison is alphabetical. `nil` leaves it to Foundation.
    private static func letterOrder(_ lhs: String, _ rhs: String) -> Bool? {
        var left = lhs.utf8.makeIterator(), right = rhs.utf8.makeIterator()
        var order: Bool?
        while true {
            let a = left.next(), b = right.next()
            if a == nil, b == nil { return order }
            // Everything has to be a letter: a combining mark further on, for
            // instance, would change the letter it follows.
            if let a = a {
                let folded = a | 0x20
                guard folded >= 97, folded <= 122 else { return nil }
                if order == nil, let b = b, folded != b | 0x20 { order = folded < b | 0x20 }
            }
            if let b = b {
                let folded = b | 0x20
                guard folded >= 97, folded <= 122 else { return nil }
            }
            if order == nil, a == nil || b == nil { order = a == nil }
        }
    }
}
