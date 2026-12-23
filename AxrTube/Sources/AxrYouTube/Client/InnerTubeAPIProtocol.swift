import Foundation

/// Каталог YouTube глазами экранов: ленты, каналы, поиск, плейлисты. В тестах его
/// подменяет `MockInnerTubeAPI`.
public protocol InnerTubeAPIProtocol: AnyObject, Sendable {
    // Вход
    func applyAuthSnapshot(_ snapshot: AuthSessionSnapshot) async
    func setAuthToken(_ token: String?) async
    func setSAPISID(_ value: String?) async

    // Ленты. Без `continuationToken` приходит первая страница.
    func fetchHome(continuationToken: String?) async throws -> VideoGroup
    func fetchHomeRows(continuationToken: String?) async throws -> [VideoGroup]
    func fetchSubscriptions(continuationToken: String?) async throws -> VideoGroup
    func fetchHistory(continuationToken: String?) async throws -> VideoGroup
    func fetchShorts() async throws -> VideoGroup
    func fetchShortsMore(continuationToken: String) async throws -> VideoGroup
    func fetchMusic() async throws -> VideoGroup
    func fetchGaming() async throws -> VideoGroup
    func fetchNews() async throws -> VideoGroup
    func fetchLive() async throws -> VideoGroup
    func fetchSports() async throws -> VideoGroup

    // Поиск
    func search(query: String, continuationToken: String?, filter: SearchFilter) async throws -> VideoGroup
    func fetchSearchSuggestions(query: String) async throws -> [String]

    // Каналы
    func fetchSubscribedChannels() async throws -> [Channel]
    func fetchChannel(channelId: String) async throws -> (channel: Channel, videos: VideoGroup)
    func fetchChannelVideos(channelId: String, continuationToken: String?) async throws -> VideoGroup
    func fetchChannelThumbnailURL(channelId: String) async throws -> URL?

    // Библиотека
    func fetchUserPlaylists() async throws -> [PlaylistInfo]
    func fetchPlaylistVideos(playlistId: String, continuationToken: String?) async throws -> VideoGroup
    func addToWatchLater(videoId: String) async throws
    func removeFromWatchLater(videoId: String) async throws

    // Ролик
    /// День выхода по UTC, если YouTube его назвал.
    func fetchExactPublicationDate(videoId: String) async throws -> Date?
    func sendFeedback(token: String) async throws
    func sendFeedbackForVideo(videoId: String, iconType: String) async throws
}

public extension InnerTubeAPIProtocol {
    func applyAuthSnapshot(_ snapshot: AuthSessionSnapshot) async {
        await setAuthToken(snapshot.accessToken)
        await setSAPISID(snapshot.sapisid)
    }

    func fetchExactPublicationDate(videoId: String) async throws -> Date? { nil }

    func search(query: String) async throws -> VideoGroup {
        try await search(query: query, continuationToken: nil, filter: .default)
    }

    func fetchHome() async throws -> VideoGroup { try await fetchHome(continuationToken: nil) }
    func fetchHomeRows() async throws -> [VideoGroup] { try await fetchHomeRows(continuationToken: nil) }
    func fetchSubscriptions() async throws -> VideoGroup { try await fetchSubscriptions(continuationToken: nil) }
    func fetchHistory() async throws -> VideoGroup { try await fetchHistory(continuationToken: nil) }
}

extension InnerTubeAPI: InnerTubeAPIProtocol {}
