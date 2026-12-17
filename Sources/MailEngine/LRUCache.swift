/// A cache that evicts the least recently used entries once their total cost exceeds a limit.
/// Every operation is O(1).
struct LRUCache<Key: Hashable, Value> {
    private struct Node {
        var key: Key
        var value: Value
        var cost: Int
        var previous: Int?
        var next: Int?
    }

    let costLimit: Int
    private(set) var totalCost = 0
    private var slots: [Node?] = []
    private var free: [Int] = []
    private var index: [Key: Int] = [:]
    private var newest: Int?
    private var oldest: Int?

    init(costLimit: Int) { self.costLimit = costLimit }

    var count: Int { index.count }

    func contains(_ key: Key) -> Bool { index[key] != nil }

    /// Reads without marking the entry as used.
    func peek(_ key: Key) -> Value? { index[key].flatMap { slots[$0]?.value } }

    mutating func value(for key: Key) -> Value? {
        guard let slot = index[key] else { return nil }
        unlink(slot)
        linkAsNewest(slot)
        return slots[slot]?.value
    }

    mutating func insert(_ value: Value, for key: Key, cost: Int = 1) {
        remove(key)
        guard cost <= costLimit else { return }
        let node = Node(key: key, value: value, cost: cost)
        let slot: Int
        if let reused = free.popLast() {
            slot = reused
            slots[slot] = node
        } else {
            slot = slots.count
            slots.append(node)
        }
        index[key] = slot
        totalCost += cost
        linkAsNewest(slot)
        while totalCost > costLimit, let oldest, let key = slots[oldest]?.key { remove(key) }
    }

    /// Changes a value in place, without marking it as used.
    mutating func update(_ key: Key, _ body: (inout Value) -> Void) {
        guard let slot = index[key], slots[slot] != nil else { return }
        body(&slots[slot]!.value)
    }

    mutating func remove(_ key: Key) {
        guard let slot = index.removeValue(forKey: key) else { return }
        unlink(slot)
        totalCost -= slots[slot]?.cost ?? 0
        slots[slot] = nil
        free.append(slot)
    }

    mutating func removeAll() { self = LRUCache(costLimit: costLimit) }

    private mutating func unlink(_ slot: Int) {
        guard let node = slots[slot] else { return }
        if let previous = node.previous { slots[previous]?.next = node.next } else { newest = node.next }
        if let next = node.next { slots[next]?.previous = node.previous } else { oldest = node.previous }
        slots[slot]?.previous = nil
        slots[slot]?.next = nil
    }

    private mutating func linkAsNewest(_ slot: Int) {
        slots[slot]?.previous = nil
        slots[slot]?.next = newest
        if let newest { slots[newest]?.previous = slot }
        newest = slot
        if oldest == nil { oldest = slot }
    }
}
