import XCTest
@testable import SocketIO

final class SocketKeyedQueueTest: XCTestCase {
    /// Random operations against a plain array as the reference.
    func testBehavesLikeAnArrayUnderRandomOperations() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            var queue = SocketKeyedQueue<Int>()
            var reference = [(value: Int, key: Int?)]()
            for step in 0..<400 {
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<5:
                    let key = Bool.random(using: &random) ? step : nil
                    queue.append(step, key: key)
                    reference.append((step, key))
                case 5, 6:
                    let expected = reference.isEmpty ? nil : reference.removeFirst()
                    XCTAssertEqual(queue.removeFirst(key: expected?.key), expected?.value)
                case 7, 8:
                    guard let victim = reference.filter({ $0.key != nil }).randomElement(using: &random) else { break }
                    reference.removeAll { $0.value == victim.value }
                    XCTAssertEqual(queue.remove(key: victim.key!), victim.value)
                    XCTAssertNil(queue.remove(key: victim.key!))
                default:
                    guard !reference.isEmpty else { break }
                    reference[0].value += 10_000
                    queue.replaceFirst(with: reference[0].value)
                }
                XCTAssertEqual(queue.count, reference.count)
                XCTAssertEqual(queue.isEmpty, reference.isEmpty)
                XCTAssertEqual(queue.first, reference.first?.value)
                XCTAssertEqual(Set(queue.keys), Set(reference.compactMap(\.key)))
            }
            XCTAssertEqual(queue.removeAll(), reference.map(\.value))
            XCTAssertTrue(queue.isEmpty)
            XCTAssertNil(queue.removeFirst())
        }
    }

    func testReleasesRemovedElements() {
        final class Payload {}
        var queue = SocketKeyedQueue<Payload>()
        weak var first: Payload?
        weak var second: Payload?
        do {
            let one = Payload(), two = Payload(), three = Payload()
            first = one; second = two
            queue.append(one, key: 1)
            queue.append(two, key: 2)
            queue.append(three, key: 3)
        }
        _ = queue.remove(key: 2)
        XCTAssertNil(second)
        XCTAssertNotNil(first)
        _ = queue.removeFirst(key: 1)
        XCTAssertNil(first)
        XCTAssertEqual(queue.count, 1)
    }
}
