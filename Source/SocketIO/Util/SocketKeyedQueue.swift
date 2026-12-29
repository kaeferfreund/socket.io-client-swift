import Foundation

/// FIFO with constant-time append, removal at the front and removal by key.
///
/// The emit buffers hold every packet made while offline, and each of them can
/// be withdrawn on its own when its acknowledgement times out. Searching or
/// shifting an array for every withdrawal makes that quadratic.
internal struct SocketKeyedQueue<Element> {
    private struct Slot {
        let key: Int?
        var element: Element?
    }

    private var slots = [Slot]()
    /// Index of the first slot that is still occupied, unless the queue is empty.
    private var head = 0
    /// The newest slot of every key.
    private var positions = [Int: Int]()
    /// Keys that were added again while an element with the same key was held.
    private var repeated = Set<Int>()

    private(set) var count = 0
    var isEmpty: Bool { count == 0 }
    var first: Element? { count == 0 ? nil : slots[head].element }
    /// The keys of the elements that were added with one, in no particular order.
    var keys: Dictionary<Int, Int>.Keys { positions.keys }

    mutating func append(_ element: Element, key: Int? = nil) {
        if let key = key, positions.updateValue(slots.count, forKey: key) != nil { repeated.insert(key) }
        slots.append(Slot(key: key, element: element))
        count += 1
    }

    mutating func replaceFirst(with element: Element) {
        guard count > 0 else { return }
        slots[head].element = element
    }

    mutating func removeFirst() -> Element? {
        guard count > 0 else { return nil }
        if let key = slots[head].key, positions[key] == head {
            positions[key] = nil
            repeated.remove(key)
        }
        return clearSlot(head)
    }

    /// Removes the newest element with `key`.
    mutating func remove(key: Int) -> Element? {
        guard let position = positions.removeValue(forKey: key) else { return nil }
        if repeated.contains(key) {
            let older = slots[head..<position].lastIndex { $0.key == key && $0.element != nil }
            positions[key] = older
            if older == nil { repeated.remove(key) }
        }
        return clearSlot(position)
    }

    /// Empties the queue and returns what it held, in order.
    @discardableResult
    mutating func removeAll() -> [Element] {
        let held = count == 0 ? [] : slots[head...].compactMap { $0.element }
        self = SocketKeyedQueue()
        return held
    }

    private mutating func clearSlot(_ index: Int) -> Element? {
        let element = slots[index].element
        slots[index].element = nil
        count -= 1
        guard count > 0 else {
            slots.removeAll(keepingCapacity: slots.count <= 64)
            head = 0
            return element
        }
        while slots[head].element == nil { head += 1 }
        // Free slots can lie anywhere: one packet that waits without a limit
        // must not keep the slots of all that came and went behind it. At least
        // half of them are free here, so this costs one move per removal.
        if slots.count > 64, count * 2 < slots.count {
            slots = slots.filter { $0.element != nil }
            head = 0
            positions.removeAll(keepingCapacity: true)
            for (index, slot) in slots.enumerated() {
                if let key = slot.key { positions[key] = index }
            }
        }
        return element
    }
}
