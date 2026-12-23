import Foundation

/// Условия поиска. YouTube принимает их одной строкой: это сообщение protobuf в base64.
/// Числа в перечислениях и номера полей заданы YouTube, ноль означает «не задано».
public struct SearchFilter: Sendable, Equatable {
    public enum SortOrder: Int, CaseIterable, Sendable {
        case relevance, rating, uploadDate, viewCount

        public var label: String { ["Relevance", "Rating", "Upload date", "View count"][rawValue] }
    }

    public enum UploadDate: Int, CaseIterable, Sendable {
        case anytime, lastHour, today, thisWeek, thisMonth, thisYear

        public var label: String {
            ["Anytime", "Last hour", "Today", "This week", "This month", "This year"][rawValue]
        }
    }

    public enum VideoType: Int, CaseIterable, Sendable {
        case any, video, channel, playlist, movie

        public var label: String { ["Any type", "Video", "Channel", "Playlist", "Movie"][rawValue] }
    }

    public enum Duration: Int, CaseIterable, Sendable {
        case any, short, medium, long

        public var label: String {
            ["Any duration", "Under 4 minutes", "4 – 20 minutes", "Over 20 minutes"][rawValue]
        }
    }

    public var sortOrder: SortOrder
    public var uploadDate: UploadDate
    public var type: VideoType
    public var duration: Duration

    public init(sortOrder: SortOrder = .relevance, uploadDate: UploadDate = .anytime,
                type: VideoType = .any, duration: Duration = .any) {
        (self.sortOrder, self.uploadDate, self.type, self.duration) = (sortOrder, uploadDate, type, duration)
    }

    public static let `default` = SearchFilter()
    public var isDefault: Bool { self == .default }

    /// `nil`, когда условий нет.
    public func encodedParams() -> String? {
        let limits = Self.numbers([uploadDate.rawValue, type.rawValue, duration.rawValue])
        var message = Self.numbers([sortOrder.rawValue])
        if !limits.isEmpty { message += [2 << 3 | 2, UInt8(limits.count)] + limits }
        return message.isEmpty ? nil : Data(message).base64EncodedString()
    }

    /// Поля 1, 2, 3… с числами. Все они меньше 128 и занимают один байт.
    private static func numbers(_ values: [Int]) -> [UInt8] {
        values.enumerated().flatMap { index, value in
            value == 0 ? [] : [UInt8((index + 1) << 3), UInt8(value)]
        }
    }
}
