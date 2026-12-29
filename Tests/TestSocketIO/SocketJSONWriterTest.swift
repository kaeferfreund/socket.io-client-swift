import XCTest
@testable import SocketIO

/// The writer replaced `JSONSerialization` for outgoing packets and must not
/// change a single byte on the wire.
final class SocketJSONWriterTest: XCTestCase {
    private func written(_ value: Any) throws -> String {
        var normalizer = SocketEmitNormalizer(allowBinary: false)
        var writer = SocketJSONWriter()
        try writer.write(try normalizer.normalize(value))
        return String(decoding: writer.output, as: UTF8.self)
    }
    private func reference(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]),
               as: UTF8.self)
    }

    func testEveryScalarIsEscapedLikeJSONSerialization() throws {
        var text = ""
        for value in UInt32(0)...0x2FFF { if let scalar = Unicode.Scalar(value) { text.unicodeScalars.append(scalar) } }
        for value: UInt32 in [0xD7FF, 0xE000, 0xFEFF, 0xFFFD, 0xFFFF, 0x10000, 0x1F600, 0x10FFFF] {
            text.unicodeScalars.append(Unicode.Scalar(value)!)
        }
        XCTAssertEqual(try written([text]), try reference([text]))
    }

    func testNumbersAreSpelledLikeJSONSerialization() throws {
        var numbers: [NSNumber] = [
            0, -0.0, 1, -1, 0.1, -0.1, 100.0, 1e15, 1e16, 1e17, 123_456_789_012_345_678.0, 1e21, 1e22, 1e-5, 1e-7, 5e-324,
            1.7976931348623157e308, true, false, NSNumber(value: Float(0.1)), NSNumber(value: Int8(-3)),
            NSNumber(value: UInt8.max), NSNumber(value: UInt32.max), NSNumber(value: Int64.min), NSNumber(value: Int64.max),
            NSNumber(value: UInt64.max), NSNumber(value: UInt64(Int64.max) + 1), NSNumber(value: Int64.min + 1),
            NSDecimalNumber(string: "1.10"), NSDecimalNumber(string: "123456789012345678901234567890.5"),
            NSDecimalNumber(string: "1e40"), NSDecimalNumber(string: "-0.000001")
        ]
        for _ in 0..<4_000 {
            numbers.append(NSNumber(value: Int64.random(in: .min ... .max) >> Int64.random(in: 0..<64)))
            numbers.append(NSNumber(value: Double.random(in: -1...1) * pow(10, Double(Int.random(in: -30...30)))))
            numbers.append(NSNumber(value: Double(Int.random(in: -100_000...100_000)) / 100))
            let bits = Double(bitPattern: UInt64.random(in: .min ... .max))
            if bits.isFinite { numbers.append(NSNumber(value: bits)) }
        }
        for number in numbers { XCTAssertEqual(try written([number]), try reference([number])) }
    }

    func testKeysAreOrderedLikeJSONSerialization() throws {
        // Foundation's order of keys that mix several accented letters is its own.
        let alphabet = Array("aabcABCzZ_-0129 .~/\"\\$@:+()[]{}#")
        let letters = Array("abcABCyz")
        for round in 0..<3_000 {
            let source = round % 2 == 0 ? alphabet : letters
            var object = [String: Any]()
            for index in 0..<Int.random(in: 2...9) {
                object[String((0..<Int.random(in: 0...6)).map { _ in source.randomElement()! })] = index
            }
            XCTAssertEqual(try written([object]), try reference([object]))
        }
        let accented = ["zebra": 1, "äpfel": 2, "Apfel": 3, "日本": 4, "😀": 5, "école": 6, "item10": 7, "item9": 8]
        XCTAssertEqual(try written([accented]), try reference([accented]))
    }

    func testRandomGraphsMatchJSONSerialization() throws {
        func value(_ depth: Int) -> Any {
            switch Int.random(in: 0..<(depth > 4 ? 6 : 10)) {
            case 0: return NSNull()
            case 1: return Bool.random()
            case 2: return Int.random(in: -1_000...1_000)
            case 3: return Double.random(in: -10...10)
            case 4: return ["", "plain", "quote \" slash / back \\ \n\t\u{1}", "äöü 😀"].randomElement()!
            case 5: return NSString(string: "foundation")
            case 6: return (0..<Int.random(in: 0...4)).map { _ in value(depth + 1) }
            case 7: return NSArray(array: (0..<Int.random(in: 0...4)).map { _ in value(depth + 1) })
            case 8: return Dictionary(uniqueKeysWithValues: (0..<Int.random(in: 0...4)).map { ("key\($0)", value(depth + 1)) })
            default: return NSDictionary(dictionary: ["b": value(depth + 1), "A": value(depth + 1)])
            }
        }
        for _ in 0..<2_000 {
            let graph = [value(0), value(0)]
            XCTAssertEqual(try written(graph), try reference(graph))
        }
    }

    func testAttachmentsAreNumberedInTheOrderTheyAreWritten() throws {
        let items: [Any] = ["x", Data([1]), ["b": Data([2]), "A": Data([3])] as [String: Any], Data([4])]
        let packet = SocketPacket.packetFromEmit(items, id: 5, nsp: "/n", ack: false)
        XCTAssertEqual(try packet.encodedPacketString(), """
            54-/n,5["x",{"_placeholder":true,"num":0},{"A":{"_placeholder":true,"num":1},\
            "b":{"_placeholder":true,"num":2}},{"_placeholder":true,"num":3}]
            """)
        XCTAssertEqual(packet.binary, [Data([1]), Data([3]), Data([2]), Data([4])])
    }

    /// Every level that passes validation has to be sendable from a dispatch
    /// worker, whose stack is far smaller than the main thread's.
    func testTheDeepestPayloadCanBeSentFromAWorkerThread() {
        let queue = DispatchQueue(label: "test.writer.depth")
        let manager = SocketManager(socketURL: URL(string: "http://localhost:1")!,
                                    config: [.log(false), .handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let socket = manager.defaultSocket
        let kinds: [(Any) -> Any] = [{ [$0] }, { ["k": $0] }, { NSArray(object: $0) }, { NSDictionary(dictionary: ["k": $0]) }]
        for (index, wrap) in kinds.enumerated() {
            for binary in [false, true] {
                let sent = expectation(description: "sent")
                queue.async {
                    socket.setTestStatus(.connected)
                    var value: Any = binary ? Data([1]) : 1
                    for _ in 0..<(SocketPacket.maximumEmitNestingDepth - 2) { value = wrap(value) }
                    socket.emit("deep", with: [value as! SocketData], completion: nil)
                    socket.emit("deep", with: [value as! SocketData], ack: { _, _ in })
                    sent.fulfill()
                }
                wait(for: [sent], timeout: 10)
                XCTAssertEqual(engine.sentPackets.count, 2, "kind \(index)")
                // What we send, a server may send back.
                for (text, attachments) in engine.sentPackets {
                    let decoded = expectation(description: "decoded")
                    queue.async {
                        var packet = try? manager.parseString(text)
                        XCTAssertNotNil(packet)
                        for data in attachments { XCTAssertEqual(packet?.addData(data), true) }
                        packet = nil
                        decoded.fulfill()
                    }
                    wait(for: [decoded], timeout: 10)
                }
                engine.sentPackets.removeAll()
            }
        }
    }

    func testNumbersDoNotDependOnTheLocaleOfTheApp() throws {
        let previous = String(cString: setlocale(LC_NUMERIC, nil))
        defer { _ = setlocale(LC_NUMERIC, previous) }
        XCTAssertNotNil(setlocale(LC_NUMERIC, "de_DE.UTF-8"))
        let data: [Any] = ["price", 1.5]
        let packet = try SocketPacket.packetFromEmit(data, id: -1, nsp: "/", ack: false).encodedPacketString()
        let foundation = try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
        XCTAssertEqual(packet, "2" + String(decoding: foundation, as: UTF8.self))
    }
}
