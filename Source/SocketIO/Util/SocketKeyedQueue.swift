import Foundation

/// FIFO with constant-time append, removal at the front and removal by key.
///
/// The emit buffers hold every packet made while offline, and each of them can
/// be withdrawn on its own when its acknowledgement times out. Searching or
/// shifting an array for every withdrawal makes that quadratic.
internal struct SocketKeyedQueue<Element> {
    private var slots = [Element?]()
    /// Index of the first slot that is still occupied, unless the queue is empty.
    private var head = 0
    /// Position of `slots[0]`; positions stay valid when the storage is compacted.
    private var base = 0
    private var positions = [Int: Int]()

    private(set) var count = 0
    var isEmpty: Bool { count == 0 }
    var first: Element? { count == 0 ? nil : slots[head] }
    /// The keys of the elements that were added with one, in no particular order.
    var keys: Dictionary<Int, Int>.Keys { positions.keys }

    mutating func append(_ element: Element, key: Int? = nil) {
        if let key = key { positions[key] = base + slots.count }
        slots.append(element)
        count += 1
    }

    mutating func replaceFirst(with element: Element) {
        guard count > 0 else { return }
        slots[head] = element
    }

    mutating func removeFirst(key: Int? = nil) -> Element? {
        guard count > 0 else { return nil }
        if let key = key, positions[key] == base + head { positions[key] = nil }
        return clearSlot(head)
    }

    mutating func remove(key: Int) -> Element? {
        guard let position = positions.removeValue(forKey: key) else { return nil }
        return clearSlot(position - base)
    }

    /// Empties the queue and returns what it held, in order.
    @discardableResult
    mutating func removeAll() -> [Element] {
        let held = count == 0 ? [] : slots[head...].compactMap { $0 }
        self = SocketKeyedQueue()
        return held
    }

    private mutating func clearSlot(_ index: Int) -> Element? {
        let element = slots[index]
        slots[index] = nil
        count -= 1
        guard count > 0 else {
            base += slots.count
            slots.removeAll(keepingCapacity: slots.count <= 64)
            head = 0
            return element
        }
        while slots[head] == nil { head += 1 }
        // Dropping the free front half costs one move per element at most.
        if head >= 32, head * 2 >= slots.count {
            slots.removeFirst(head)
            base += head
            head = 0
        }
        return element
    }
}
