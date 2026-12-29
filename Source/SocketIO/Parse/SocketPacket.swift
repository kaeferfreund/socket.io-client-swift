//
//  SocketPacket.swift
//  Socket.IO-Client-Swift
//
//  Created by Erik Little on 1/18/15.
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.
//

import Foundation
import CoreFoundation

/// A struct that represents a socket.io packet.
public struct SocketPacket : CustomStringConvertible {
    // MARK: Properties

    private static let logType = "SocketPacket"

    /// The namespace for this packet.
    public let nsp: String

    /// If > 0 then this packet is using acking.
    public let id: Int

    /// The type of this packet.
    public let type: PacketType

    /// An array of binary data for this packet.
    public internal(set) var binary: [Data]

    /// The data for this event.
    ///
    /// Note: This includes all data inside of the socket.io packet payload array, which includes the event name for
    /// event type packets.
    public internal(set) var data: [Any]

    /// Returns the payload for this packet, minus the event name if this is an event or binaryEvent type packet.
    public var args: [Any] {
        if type == .event || type == .binaryEvent && data.count != 0 {
            return Array(data.dropFirst())
        } else {
            return data
        }
    }

    private let placeholders: Int
    /// The payload of an outgoing packet, written together with its attachments.
    private var encodedPayload: String?
    internal private(set) var receivedBinaryBytes = 0
    internal private(set) var reconstructionFailed = false

    /// A string representation of this packet.
    public var description: String {
        return "SocketPacket {type: \(String(type.rawValue)); data: " +
            "\(String(describing: data)); id: \(id); placeholders: \(placeholders); nsp: \(nsp)}"
    }

    /// The event name for this packet.
    public var event: String {
        return data.first.map { String(describing: $0) } ?? ""
    }

    /// A string representation of this packet.
    ///
    /// **17.0.0**: prefer `encodedPacketString()`. Every emit path in this
    /// client validates its payload and throws before a packet is created, so
    /// the empty-payload fallback below can no longer put a different packet on
    /// the wire; it remains only for code that builds a `SocketPacket` by hand.
    public var packetString: String {
        do {
            return try encodedPacketString()
        } catch {
            DefaultSocketLogger.Logger.error(
                "Error creating JSON object in SocketPacket.packetString: \(error). " +
                "Use encodedPacketString() to handle this instead of encoding an empty payload.",
                type: SocketPacket.logType
            )

            return createHeaderString() + (type.carriesArgumentArray ? "[]" : "")
        }
    }

    /// The wire string for this packet, or a `SocketPacketError` describing why
    /// the payload cannot be represented as JSON.
    ///
    /// JS-aligned with `Encoder.encodeAsString` in `socket.io-parser/lib/index.ts`:
    /// `JSON.stringify` either produces the value or throws — it never silently
    /// substitutes a different payload.
    public func encodedPacketString() throws -> String {
        return try createHeaderString() + (payloadJSON() ?? "")
    }

    init(type: PacketType, data: [Any] = [Any](), id: Int = -1, nsp: String, placeholders: Int = 0,
         binary: [Data] = [Data]()) {
        self.data = data
        self.id = id
        self.nsp = nsp
        self.type = type
        self.placeholders = placeholders
        self.binary = binary
    }

    /// Adds one complete attachment without trusting unvalidated placeholder indices.
    mutating func addData(_ data: Data) -> Bool {
        // The payload does not change between attachments, so it is checked once.
        guard !reconstructionFailed, placeholders > 0, binary.count < placeholders,
              !binary.isEmpty || Self.validPlaceholders(in: self.data, count: placeholders) else {
            reconstructionFailed = true
            binary.removeAll()
            return false
        }
        let total = receivedBinaryBytes.addingReportingOverflow(data.count)
        guard !total.overflow else { reconstructionFailed = true; binary.removeAll(); return false }
        receivedBinaryBytes = total.partialValue
        binary.append(data)
        guard binary.count == placeholders else { return false }
        fillInPlaceholders()
        return true
    }

    /// JSON booleans bridge to NSNumber too, but are not numeric event names or indices.
    static func isJSONNumber(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID()
    }

    private static func placeholderIndex(_ value: Any?, count: Int) -> Int? {
        guard let value = value, isJSONNumber(value), let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double < Double(count),
              let index = Int(exactly: double), index < count else { return nil }
        return index
    }

    /// Iterative validation prevents a malformed binary header from retaining data
    /// until its last attachment, or crashing while recursively replacing a marker.
    static func validPlaceholders(in data: [Any], count: Int) -> Bool {
        var pending = data
        while let object = pending.popLast() {
            if let dictionary = object as? JSON {
                if let marker = dictionary["_placeholder"] as? NSNumber,
                   CFGetTypeID(marker) == CFBooleanGetTypeID(), marker.boolValue {
                    guard placeholderIndex(dictionary["num"], count: count) != nil else { return false }
                } else {
                    // Only the actual JSON Boolean true is a binary marker.
                    // Other ordinary dictionary values remain application data.
                    pending.append(contentsOf: dictionary.values)
                }
            } else if let array = object as? [Any] { pending.append(contentsOf: array) }
        }
        return true
    }

    /// The JSON body JS appends after the header, or `nil` when JS appends
    /// nothing (`if (null != obj.data)` in `Encoder.encodeAsString`).
    ///
    /// CONNECT, DISCONNECT and CONNECT_ERROR carry a single value — an object,
    /// a string, or nothing at all — while EVENT and ACK carry the argument
    /// array. Swift stores both shapes in `data`, so the single-value types
    /// encode `data.first` as a JSON fragment.
    private func payloadJSON() throws -> String? {
        if let encodedPayload = encodedPayload { return encodedPayload }
        guard type.carriesArgumentArray else {
            guard let first = data.first else { return nil }

            return try SocketPacket.jsonString(from: first, fragmentsAllowed: true)
        }

        return try SocketPacket.jsonString(from: data, fragmentsAllowed: false)
    }

    /// The wire JSON of a value that has not been validated yet: hand-built
    /// packets and CONNECT payloads.
    static func jsonString(from value: Any, fragmentsAllowed: Bool) throws -> String {
        var normalizer = SocketEmitNormalizer(allowBinary: false)
        let normalized = try normalizer.normalize(value)
        guard fragmentsAllowed || normalized is [Any] || normalized is [String: Any] else {
            throw SocketPacketError.unserializablePayload(String(describing: Swift.type(of: value)))
        }
        var writer = SocketJSONWriter()
        try writer.write(normalized)
        return String(decoding: writer.output, as: UTF8.self)
    }

    private func createHeaderString() -> String {
        let typeString = String(type.rawValue)
        // Binary count?
        let binaryCountString = typeString + (type.isBinary ? "\(String(binary.count))-" : "")
        // Namespace?
        let nspString = binaryCountString + (nsp != "/" ? "\(nsp)," : "")
        // Ack number?
        return nspString + (id != -1 ? String(id) : "")
    }

    /// Puts the received attachments in place of their markers.
    ///
    /// Keeps its own stack: the server decides how deep a payload is nested, and
    /// a dispatch worker thread runs out of stack long before the parser's limit.
    private mutating func fillInPlaceholders() {
        let attachments = binary
        data = SocketJSONTree.copy(data) { value, _ in
            guard let dictionary = value as? JSON,
                  let marker = dictionary["_placeholder"] as? NSNumber,
                  CFGetTypeID(marker) == CFBooleanGetTypeID(), marker.boolValue,
                  let index = Self.placeholderIndex(dictionary["num"], count: attachments.count) else { return nil }
            return attachments[index]
        }
    }
}

/// Copies nested arrays and dictionaries.
internal enum SocketJSONTree {
    private struct Frame {
        var pending: [Any]
        /// Empty for an array.
        let keys: [String]
        let isArray: Bool
        var next = 0
    }

    /// Returns new containers with the values of `items`. `replace` sees every
    /// value first; `nil` keeps a scalar and goes through a container.
    ///
    /// Keeps its own stack: the server decides how deep a payload is nested, and
    /// a dispatch worker thread runs out of stack long before the parser's limit.
    /// It is also told how deep the value is nested, because locally supplied
    /// containers can hold themselves.
    static func copy(_ items: [Any], replacing replace: (Any, Int) throws -> Any?) rethrows -> [Any] {
        var stack = [Frame(pending: items, keys: [], isArray: true)]
        while true {
            let top = stack.count - 1, position = stack[top].next
            guard position < stack[top].pending.count else {
                let frame = stack.removeLast()
                guard top > 0 else { return frame.pending }
                stack[top - 1].pending[stack[top - 1].next] = frame.isArray
                    ? frame.pending : [String: Any](uniqueKeysWithValues: zip(frame.keys, frame.pending))
                stack[top - 1].next += 1
                continue
            }
            let value = stack[top].pending[position]
            if let replacement = try replace(value, stack.count) {
                stack[top].pending[position] = replacement
                stack[top].next += 1
            } else if let dictionary = value as? [String: Any] {
                // Replaced by its copy once that is complete.
                stack.append(Frame(pending: Array(dictionary.values), keys: Array(dictionary.keys), isArray: false))
            } else if let array = value as? [Any] {
                stack.append(Frame(pending: array, keys: [], isArray: true))
            } else {
                stack[top].next += 1
            }
        }
    }
}

public extension SocketPacket {
    // MARK: PacketType enum

    /// The type of packets.
    enum PacketType: Int {
        // MARK: Cases

        /// Connect: 0
        case connect

        /// Disconnect: 1
        case disconnect

        /// Event: 2
        case event

        /// Ack: 3
        case ack

        /// Error: 4
        case error

        /// Binary Event: 5
        case binaryEvent

        /// Binary Ack: 6
        case binaryAck

        // MARK: Properties

        /// Whether or not this type is binary
        public var isBinary: Bool {
            return self == .binaryAck || self == .binaryEvent
        }

        /// Whether the wire payload of this type is the argument array.
        /// CONNECT, DISCONNECT and CONNECT_ERROR carry a single value instead
        /// (`Encoder.encodeAsString` in `socket.io-parser/lib/index.ts`).
        public var carriesArgumentArray: Bool {
            switch self {
            case .event, .ack, .binaryEvent, .binaryAck:
                return true
            case .connect, .disconnect, .error:
                return false
            }
        }
    }
}

/// Why an outgoing payload cannot be put on the wire.
///
/// JS `JSON.stringify` never changes the operation: it either produces the
/// value or throws. This client does the same — an emit whose payload cannot
/// be represented fails with one of these before any buffer, retry queue or
/// transport write sees it.
public enum SocketPacketError : Error, LocalizedError, CustomStringConvertible {
    // MARK: Cases

    /// A value with no JSON representation, e.g. a custom class, a `URL`, or
    /// `Data` in an emit made through `rawEmitView` (which does not shred
    /// binary into attachments). `path` locates it inside the emitted items.
    case unsupportedValue(path: String, type: String)

    /// A dictionary whose keys are not strings. JSON objects are string-keyed,
    /// and JS objects always are.
    case nonStringKey(path: String)

    /// The object graph is nested deeper than `SocketPacket.maximumEmitNestingDepth`.
    case nestingTooDeep(path: String, limit: Int)

    /// A Foundation array or dictionary refers to an ancestor in the payload.
    case cyclicPayload(path: String)

    /// The encoder's per-payload traversal budget was exceeded.
    case tooManyNodes(limit: Int)

    /// Escaped JSON plus binary attachment allowance exceeds the payload budget.
    case payloadTooLarge(limit: Int)

    /// The payload could not be written as JSON.
    case unserializablePayload(String)

    // MARK: Properties

    /// A description of this error.
    public var description: String {
        switch self {
        case let .unsupportedValue(path, type):
            return "\(path) is a \(type), which has no JSON representation"
        case let .nonStringKey(path):
            return "\(path) is a dictionary with a non-String key; JSON objects are string-keyed"
        case let .nestingTooDeep(path, limit):
            return "\(path) is nested deeper than the \(limit) level encoder limit"
        case let .cyclicPayload(path):
            return "\(path) contains a cyclic Foundation container"
        case let .tooManyNodes(limit):
            return "the payload exceeds the \(limit) node encoder limit"
        case let .payloadTooLarge(limit):
            return "the payload exceeds the \(limit) byte encoder budget"
        case let .unserializablePayload(reason):
            return "the payload cannot be serialized: \(reason)"
        }
    }

    /// :nodoc:
    public var errorDescription: String? {
        return description
    }
}

extension SocketPacket {
    private static func findType(_ binCount: Int, ack: Bool) -> PacketType {
        if binCount == 0 { return ack ? .ack : .event }
        return ack ? .binaryAck : .binaryEvent
    }

    /// Maximum outgoing object-graph depth, matching the decoder's default.
    public static let maximumEmitNestingDepth = 512

    /// Maximum nodes per payload, including repeated values and dictionary keys.
    public static let maximumEmitNodeCount = 1_000_000

    /// Conservative per-payload byte budget: escaped JSON plus binary bytes and
    /// 64 bytes per attachment placeholder. This is not a total queue/RSS limit.
    public static let maximumEmitPayloadBytes = 64 * 1024 * 1024

    /// `Date.prototype.toJSON()` — `toISOString()`, i.e. UTC with exactly three
    /// fractional-second digits and a `Z` suffix (`2024-01-02T03:04:05.678Z`).
    /// Years outside 0000–9999, which JS writes in its expanded `±YYYYYY` form,
    /// are not reproduced.
    ///
    /// Shared: it is configured once here and only ever read afterwards, and
    /// `DateFormatter.string(from:)` is documented as safe to call concurrently.
    private static let iso8601Formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"

        return formatter
    }()

    /// The string JS `JSON.stringify(date)` produces for `date`.
    public static func iso8601String(from date: Date) -> String {
        return iso8601Formatter.string(from: date)
    }

    /// Applies JS `JSON.stringify` semantics to the items of an emit, and
    /// throws a `SocketPacketError` for anything that has no JSON form.
    ///
    /// - `Date`/`NSDate` become their ISO-8601 string, at any depth, because
    ///   that is what `Date.prototype.toJSON()` returns.
    /// - Non-finite numbers become `null`, because `JSON.stringify(NaN)` and
    ///   `JSON.stringify(Infinity)` are `"null"`. `JSONSerialization` would
    ///   otherwise reject the whole payload.
    /// - `Data` stays put when `allowBinary` is set (the shredder turns it into
    ///   an attachment placeholder) and is an error otherwise.
    /// - Everything else that JSON cannot represent throws, instead of the
    ///   pre-17.0.0 behaviour of sending an empty payload.
    ///
    /// - parameter items: The emitted items, after `socketRepresentation()`.
    /// - parameter allowBinary: Whether `Data` will be shredded into attachments.
    public static func jsonSafeEmitData(_ items: [Any], allowBinary: Bool) throws -> [Any] {
        var normalizer = SocketEmitNormalizer(allowBinary: allowBinary)
        guard let normalized = try normalizer.normalize(items) as? [Any] else {
            throw SocketPacketError.unserializablePayload("expected an argument array")
        }
        return normalized
    }

    /// An outgoing EVENT or ACK, written in one pass: `binary` holds the
    /// attachments its payload refers to.
    ///
    /// - parameter normalized: `items` come from `jsonSafeEmitData`.
    static func packetFromEmit(_ items: [Any], id: Int, nsp: String, ack: Bool, checkForBinary: Bool = true,
                               normalized: Bool = false) -> SocketPacket {
        var writer = SocketJSONWriter()
        do {
            try writer.write(normalized ? items : try jsonSafeEmitData(items, allowBinary: checkForBinary))
        } catch {
            // `encodedPacketString()` reports what is wrong with the payload.
            return SocketPacket(type: findType(0, ack: ack), data: items, id: id, nsp: nsp)
        }
        var packet = SocketPacket(type: findType(writer.attachments.count, ack: ack), data: items, id: id, nsp: nsp,
                                  binary: writer.attachments)
        packet.encodedPayload = String(decoding: writer.output, as: UTF8.self)
        return packet
    }
}

/// Per-encoding traversal state. Foundation containers are visited by identity
/// through CoreFoundation, never by recursively bridging them to Swift values.
/// Only ancestors are retained in `ancestors`, so shared acyclic subgraphs are
/// legal. Counts include repeated occurrences (and object keys), not identities.
///
/// The traversal keeps its own stack: a payload within the nesting limit must
/// not depend on the stack size of the thread it is emitted on. Use one
/// normalizer per payload.
internal struct SocketEmitNormalizer {
    private let maximumNodes: Int
    private let maximumBytes: Int
    private var nodesLeft: Int
    private var bytesLeft: Int
    private var ancestors = Set<ObjectIdentifier>()
    let allowBinary: Bool

    init(allowBinary: Bool,
         maximumNodes: Int = SocketPacket.maximumEmitNodeCount,
         maximumBytes: Int = SocketPacket.maximumEmitPayloadBytes) {
        self.allowBinary = allowBinary
        self.maximumNodes = max(0, maximumNodes)
        self.maximumBytes = max(0, maximumBytes)
        self.nodesLeft = max(0, maximumNodes)
        self.bytesLeft = max(0, maximumBytes)
    }

    // MARK: Traversal

    private enum Source {
        case array([Any])
        case dictionary([String: Any])
        case foundationArray(NSArray)
        case foundationDictionary(NSDictionary, keys: [UnsafeRawPointer?], values: [UnsafeRawPointer?])
    }

    /// A container whose children are being visited.
    private struct Frame {
        let source: Source
        let count: Int
        let isArray: Bool
        var next = 0
        var position: Dictionary<String, Any>.Index?
        var identity: ObjectIdentifier?
        var items = [Any]()
        var entries = [String: Any]()
        var key = ""
    }

    /// Locates the child being visited. Only built for an error. Keys may be
    /// unbounded, so a dictionary entry is given by its position.
    private static func path(_ root: String, _ stack: ArraySlice<Frame>) -> String {
        stack.reduce(root) { $0 + ($1.isArray ? "[\($1.next - 1)]" : ".value[\($1.next - 1)]") }
    }

    mutating func normalize(_ value: Any, depth: Int = -1, path root: String = "payload") throws -> Any {
        var stack = [Frame]()
        var finished = try visit(value, depth: depth, root: root, stack: &stack)
        while true {
            if let value = finished {
                guard let top = stack.indices.last else { return value }
                if stack[top].isArray { stack[top].items.append(value) }
                else { stack[top].entries[stack[top].key] = value }
            }
            let top = stack.count - 1
            guard stack[top].next < stack[top].count else {
                let frame = stack.removeLast()
                if let identity = frame.identity { ancestors.remove(identity) }
                finished = frame.isArray ? frame.items : frame.entries
                continue
            }
            let child = try nextChild(in: &stack, root: root)
            finished = try visit(child, depth: depth + stack.count, root: root, stack: &stack)
        }
    }

    /// Advances the innermost container. A key is charged before its value.
    private mutating func nextChild(in stack: inout [Frame], root: String) throws -> Any {
        let top = stack.count - 1
        let index = stack[top].next
        stack[top].next = index + 1
        switch stack[top].source {
        case .array(let items):
            return items[index]
        case .dictionary(let dictionary):
            let position = stack[top].position ?? dictionary.startIndex
            stack[top].position = dictionary.index(after: position)
            let entry = dictionary[position]
            try consumeNode()
            stack[top].key = try string(entry.key)
            try consumeBytes(1) // colon
            return entry.value
        case .foundationArray(let array):
            guard let pointer = CFArrayGetValueAtIndex(unsafeBitCast(array, to: CFArray.self), index) else {
                throw SocketPacketError.unserializablePayload("null Foundation array entry")
            }
            return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
        case .foundationDictionary(_, let keys, let values):
            guard let keyPointer = keys[index], let valuePointer = values[index],
                  let key = Unmanaged<AnyObject>.fromOpaque(keyPointer).takeUnretainedValue() as? NSString else {
                throw SocketPacketError.nonStringKey(path: Self.path(root, stack.dropLast()))
            }
            try consumeNode()
            stack[top].key = try foundationString(key)
            try consumeBytes(1)
            return Unmanaged<AnyObject>.fromOpaque(valuePointer).takeUnretainedValue()
        }
    }

    /// Returns the normalized scalar, or opens a container and returns `nil`.
    private mutating func visit(_ value: Any, depth: Int, root: String, stack: inout [Frame]) throws -> Any? {
        guard depth <= SocketPacket.maximumEmitNestingDepth else {
            throw SocketPacketError.nestingTooDeep(path: Self.path(root, stack[...]),
                                                   limit: SocketPacket.maximumEmitNestingDepth)
        }
        try consumeNode()

        // `value is AnyObject` is NOT this check: Swift values bridge to
        // AnyObject too. Inspect the dynamic metatype before any collection cast.
        if Swift.type(of: value) is AnyClass {
            let object = value as AnyObject
            if let text = object as? NSString { return try foundationString(text) }
            if let numeric = object as? NSNumber { return try number(numeric) }
            if object is NSNull { try consumeBytes(4); return NSNull() }
            if let array = object as? NSArray { return try open(array, root: root, stack: &stack) }
            if let dictionary = object as? NSDictionary { return try open(dictionary, root: root, stack: &stack) }
            if let date = object as? NSDate { return try string(SocketPacket.iso8601String(from: date as Date)) }
            if let data = object as? NSData {
                guard allowBinary else { throw unsupported("Data", root, stack) }
                guard data.length <= bytesLeft else { throw SocketPacketError.payloadTooLarge(limit: maximumBytes) }
                return try binary(data as Data, depth: depth, root: root, stack: stack)
            }
            throw unsupported(String(describing: Swift.type(of: value)), root, stack)
        }

        // Only native values reach these casts; Foundation collection casts
        // above never bridge their children recursively.
        switch value {
        case let text as String: return try string(text)
        case let integer as Int: return try number(integer as NSNumber)
        case let array as [Any]:
            try openContainer(count: array.count)
            stack.append(Frame(source: .array(array), count: array.count, isArray: true))
            stack[stack.count - 1].items.reserveCapacity(array.count)
            return nil
        case let dictionary as [String: Any]:
            try openContainer(count: dictionary.count, dictionary: true)
            stack.append(Frame(source: .dictionary(dictionary), count: dictionary.count, isArray: false))
            stack[stack.count - 1].entries.reserveCapacity(dictionary.count)
            return nil
        case let date as Date: return try string(SocketPacket.iso8601String(from: date))
        case let data as Data: return try binary(data, depth: depth, root: root, stack: stack)
        case let numeric as NSNumber: return try number(numeric)
        case is [AnyHashable: Any]: throw SocketPacketError.nonStringKey(path: Self.path(root, stack[...]))
        default: throw unsupported(String(describing: Swift.type(of: value)), root, stack)
        }
    }

    private func unsupported(_ type: String, _ root: String, _ stack: [Frame]) -> SocketPacketError {
        .unsupportedValue(path: Self.path(root, stack[...]), type: type)
    }

    private mutating func openContainer(count: Int, dictionary: Bool = false) throws {
        // Check before allocating output capacity or a dictionary's pointer table.
        guard count <= nodesLeft / (dictionary ? 2 : 1) else {
            throw SocketPacketError.tooManyNodes(limit: maximumNodes)
        }
        try consumeBytes(2 + max(0, count - 1))
    }

    private mutating func open(_ array: NSArray, root: String, stack: inout [Frame]) throws -> Any? {
        let identity = ObjectIdentifier(array)
        guard ancestors.insert(identity).inserted else {
            throw SocketPacketError.cyclicPayload(path: Self.path(root, stack[...]))
        }
        let count = CFArrayGetCount(unsafeBitCast(array, to: CFArray.self))
        try openContainer(count: count)
        var frame = Frame(source: .foundationArray(array), count: count, isArray: true)
        frame.identity = identity
        frame.items.reserveCapacity(count)
        stack.append(frame)
        return nil
    }

    private mutating func open(_ dictionary: NSDictionary, root: String, stack: inout [Frame]) throws -> Any? {
        let identity = ObjectIdentifier(dictionary)
        guard ancestors.insert(identity).inserted else {
            throw SocketPacketError.cyclicPayload(path: Self.path(root, stack[...]))
        }
        let cf = unsafeBitCast(dictionary, to: CFDictionary.self)
        let count = CFDictionaryGetCount(cf)
        try openContainer(count: count, dictionary: true)
        // The frame retains the dictionary, and with it these children.
        var keys = [UnsafeRawPointer?](repeating: nil, count: count)
        var values = [UnsafeRawPointer?](repeating: nil, count: count)
        CFDictionaryGetKeysAndValues(cf, &keys, &values)
        var frame = Frame(source: .foundationDictionary(dictionary, keys: keys, values: values), count: count, isArray: false)
        frame.identity = identity
        frame.entries.reserveCapacity(count)
        stack.append(frame)
        return nil
    }

    // MARK: Budgets

    private mutating func consumeNode() throws {
        guard nodesLeft > 0 else { throw SocketPacketError.tooManyNodes(limit: maximumNodes) }
        nodesLeft -= 1
    }

    private mutating func consumeBytes(_ count: Int) throws {
        guard count >= 0, count <= bytesLeft else {
            throw SocketPacketError.payloadTooLarge(limit: maximumBytes)
        }
        bytesLeft -= count
    }

    // MARK: Scalars

    /// Charges the escaped UTF-8 spelling.
    private mutating func string(_ value: String) throws -> String {
        guard value.utf8.count <= bytesLeft else { throw SocketPacketError.payloadTooLarge(limit: maximumBytes) }
        var value = value
        let escaping = value.withUTF8 { bytes in
            var extra = 2 // quotes
            for byte in bytes where byte < 0x30 || byte == 0x5C {
                switch byte {
                case 8, 9, 10, 12, 13, 34, 47, 92: extra += 1
                case 0..<0x20: extra += 5
                default: break
                }
            }
            return extra
        }
        try consumeBytes(value.utf8.count + escaping)
        return value
    }

    private mutating func foundationString(_ value: NSString) throws -> String {
        // UTF-16 length is a lower bound for JSON's UTF-8 spelling. Refuse a
        // huge mutable Foundation string before bridging/copying it into Swift.
        guard value.length <= bytesLeft else {
            throw SocketPacketError.payloadTooLarge(limit: maximumBytes)
        }
        return try string(value as String)
    }

    private mutating func number(_ value: NSNumber) throws -> Any {
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            try consumeBytes(value.boolValue ? 4 : 5)
        } else if let integer = SocketJSONWriter.integer(value) {
            var digits = integer < 0 ? 2 : 1
            var rest = integer.magnitude
            while rest > 9 { digits += 1; rest /= 10 }
            try consumeBytes(digits)
        } else if !value.doubleValue.isFinite {
            try consumeBytes(4)
            return NSNull()
        } else if value is NSDecimalNumber {
            try consumeBytes(value.stringValue.utf8.count)
        } else {
            // The longest spelling of a double with 17 significant digits.
            try consumeBytes(24)
        }
        return value
    }

    private mutating func binary(_ value: Data, depth: Int, root: String, stack: [Frame]) throws -> Data {
        guard allowBinary else { throw unsupported("Data", root, stack) }
        // Reserve the eventual placeholder's two keys and two scalar values now,
        // before ack registration. Its dictionary replaces the already-counted
        // Data node; its children need one further nesting level at serialization.
        guard depth < SocketPacket.maximumEmitNestingDepth else {
            throw SocketPacketError.nestingTooDeep(path: Self.path(root, stack[...]),
                                                   limit: SocketPacket.maximumEmitNestingDepth)
        }
        for _ in 0..<4 { try consumeNode() }
        try consumeBytes(value.count)
        // Conservative allowance for the attachment placeholder and index. The
        // node limit bounds the index; 64 bytes exceeds its largest JSON spelling.
        try consumeBytes(64)
        return value
    }
}
