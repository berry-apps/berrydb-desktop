/// A dictionary that holds at most `capacity` entries and drops the oldest
/// insertion first. Memo tables filled from view bodies use it so their size
/// does not grow with how many messages a session has ever shown.
struct BoundedCache<Key: Hashable, Value> {
    let capacity: Int
    private var values: [Key: Value] = [:]
    private var insertionOrder: [Key] = []

    init(capacity: Int) {
        self.capacity = max(capacity, 1)
    }

    subscript(key: Key) -> Value? { values[key] }

    mutating func insert(_ value: Value, for key: Key) {
        if values.updateValue(value, forKey: key) == nil {
            insertionOrder.append(key)
            if insertionOrder.count > capacity {
                values[insertionOrder.removeFirst()] = nil
            }
        }
    }

    mutating func remove(_ key: Key) {
        guard values.removeValue(forKey: key) != nil else { return }
        insertionOrder.removeAll { $0 == key }
    }

    mutating func removeAll() {
        values.removeAll()
        insertionOrder.removeAll()
    }
}
