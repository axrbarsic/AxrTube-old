import Foundation

/// Память с ограниченным сроком хранения. Потоки разделяет владелец.
public struct TTLCache<Key: Hashable, Value> {
    private var items: [Key: (value: Value, added: Date)] = [:]
    private let lifetime: TimeInterval
    private let capacity: Int
    private let clock: () -> Date

    public init(ttl: TimeInterval, maxEntries: Int? = nil, now: @escaping () -> Date = Date.init) {
        (lifetime, capacity, clock) = (ttl, maxEntries ?? .max, now)
    }

    public mutating func get(_ key: Key) -> Value? {
        if let item = items[key], clock().timeIntervalSince(item.added) < lifetime { return item.value }
        items[key] = nil
        return nil
    }

    public mutating func set(_ value: Value, for key: Key) {
        items[key] = (value, clock())
        guard items.count > capacity else { return }
        let oldest = items.filter { $0.key != key }.min { $0.value.added < $1.value.added }
        if let oldest { items[oldest.key] = nil }
    }

    public mutating func invalidate(_ key: Key) { items[key] = nil }
    public mutating func invalidateAll() { items = [:] }
}
