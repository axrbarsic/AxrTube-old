/// Раздел, у которого есть своя лента.
public struct BrowseSection: Identifiable, Hashable, Sendable {
    /// Значения записаны в настройках: переименовывать нельзя.
    public enum SectionType: String, CaseIterable, Codable, Sendable {
        case home, recommended, subscriptions, history, playlists, channels
        case shorts, music, news, gaming, live, sports, settings

        public var defaultTitle: String { rawValue.capitalized }
    }

    public let id: String
    public var title: String
    public var type: SectionType

    public init(id: String, title: String, type: SectionType) {
        (self.id, self.title, self.type) = (id, title, type)
    }

    public init(type: SectionType) {
        self.init(id: type.rawValue, title: type.defaultTitle, type: type)
    }

    private static func sections(_ types: SectionType...) -> [Self] { types.map(Self.init(type:)) }

    public static let defaultSections = sections(.home, .subscriptions, .history, .playlists, .channels)
    public static let allSections = defaultSections
        + sections(.recommended, .shorts, .music, .gaming, .news, .live, .sports)
}
