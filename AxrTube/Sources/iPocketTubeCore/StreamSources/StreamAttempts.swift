import Foundation

/// Какие источники уже подвели на этом ролике.
///
/// Первый отказ не закрывает источник: адреса могли устареть, а новые
/// проверяются до установки. Второй отказ подряд закрывает его, поэтому поиск
/// всегда заканчивается. Источник, который успел поиграть, считается рабочим.
public struct StreamAttempts: Sendable {
    /// Столько секунд игры доказывают, что источник был исправен.
    static let provenPlayback: TimeInterval = 30

    private var failures: [ResolvedStream.Key: Int] = [:]
    public private(set) var searches = 0

    public init() {}

    public var excluded: Set<ResolvedStream.Key> { Set(failures.filter { $0.value >= 2 }.keys) }

    public mutating func beginSearch() { searches += 1 }

    public mutating func failed(_ key: ResolvedStream.Key, playedFor seconds: TimeInterval) {
        failures[key] = seconds >= Self.provenPlayback ? 1 : failures[key, default: 0] + 1
    }
}
