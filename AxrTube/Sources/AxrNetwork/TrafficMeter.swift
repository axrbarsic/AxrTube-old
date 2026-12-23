import Foundation
import os

/// Реальный сетевой расход: байты берутся из метрик URLSession, то есть в том
/// сжатом виде, в каком прошли по сети, а не из размера распакованных данных.
public final class TrafficMeter: Sendable {
    public static let shared = TrafficMeter()
    /// Сколько секунд помнит график.
    public static let window = 60

    public struct Snapshot: Equatable, Sendable {
        /// Байты по секундам, ключ — целая секунда `timeIntervalSinceReferenceDate`.
        public var bins: [Int: Double] = [:]
        public var video = 0
        public var launch = 0

        /// Средняя скорость за две последние завершённые секунды.
        public func speed(at now: Date) -> Double {
            let second = Int(now.timeIntervalSinceReferenceDate)
            return ((bins[second - 1] ?? 0) + (bins[second - 2] ?? 0)) / 2
        }

        public func isQuiet(at now: Date) -> Bool {
            let oldest = Int(now.timeIntervalSinceReferenceDate) - TrafficMeter.window
            return !bins.contains { $0.key >= oldest && $0.value > 0 }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    public init() {}

    public var snapshot: Snapshot { state.withLock { $0 } }

    public func startVideo() { state.withLock { $0.video = 0 } }

    /// Раскладывает байты равномерно по времени, пока ответ шёл по сети.
    public func record(bytes: Int, from start: Date, to end: Date) {
        guard bytes > 0 else { return }
        let last = end.timeIntervalSinceReferenceDate
        let first = max(min(start.timeIntervalSinceReferenceDate, last - 0.001), last - Double(Self.window))
        state.withLock { value in
            value.video += bytes
            value.launch += bytes
            for second in Int(first)...Int(last) {
                let part = min(last, Double(second + 1)) - max(first, Double(second))
                if part > 0 { value.bins[second, default: 0] += Double(bytes) * part / (last - first) }
            }
            let oldest = Int(last) - Self.window - 5
            value.bins = value.bins.filter { $0.key >= oldest }
        }
    }
}

/// Делегат сетевых сессий приложения. Считает байты; наследники добавляют своё
/// поведение (например, запрет переадресации), не теряя счёта.
open class TrafficMeterDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public static let shared = TrafficMeterDelegate()

    public final func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        for part in metrics.transactionMetrics where part.resourceFetchType == .networkLoad {
            let bytes = part.countOfRequestHeaderBytesSent + part.countOfRequestBodyBytesSent
                + part.countOfResponseHeaderBytesReceived + part.countOfResponseBodyBytesReceived
            let end = part.responseEndDate ?? metrics.taskInterval.end
            TrafficMeter.shared.record(bytes: Int(bytes), from: part.responseStartDate ?? end, to: end)
        }
    }
}

public enum TrafficFormatter {
    /// Десятичные единицы, как в тарифах операторов.
    public static func bytes(_ value: Double) -> String {
        if value < 999_500 { return "\(Int((value / 1_000).rounded())) КБ" }
        let (scaled, unit) = value < 999_500_000 ? (value / 1e6, "МБ") : (value / 1e9, "ГБ")
        let text = String(format: scaled < 99.95 ? "%.1f" : "%.0f", scaled)
        return "\(text.replacingOccurrences(of: ".", with: ",")) \(unit)"
    }

    /// Килобайты без округления до мегабайт, пока число легко прочитать.
    public static func kilobytes(_ value: Int) -> String {
        guard value < 99_999_500 else { return bytes(Double(value)) }
        let digits = String(Int((Double(value) / 1_000).rounded()))
        return digits.count > 3 ? "\(digits.dropLast(3))\u{202F}\(digits.suffix(3)) КБ" : "\(digits) КБ"
    }

    public static func speed(_ value: Double) -> String { bytes(value) + "/с" }

    /// Верх шкалы меняется ступенями, чтобы график не дышал от каждого куска.
    public static func scaleTop(_ peak: Double) -> Double {
        var top = 50_000.0
        while top < peak { top *= 2 }
        return top
    }
}
