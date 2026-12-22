import Foundation
import Observation

/// A topic chip on the Home feed. "Все" is the personalised Home; the others
/// are real YouTube destination feeds, not locally invented categories.
public enum YouTubeHomeChip: String, CaseIterable, Identifiable, Sendable {
    case all, music, gaming, news, live, sports

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "Все"
        case .music: "Музыка"
        case .gaming: "Видеоигры"
        case .news: "Новости"
        case .live: "Трансляции"
        case .sports: "Спорт"
        }
    }
}

/// Home displays videos in the order of the service response.
/// A refresh keeps the previous page visible until the replacement
/// arrives. Pagination never delays a first page that already has results.
@MainActor
@Observable
public final class YouTubeHomeFeedModel {
    public private(set) var videos: [Video] = []
    public private(set) var chip: YouTubeHomeChip = .all
    public private(set) var isLoading = false
    public private(set) var isLoadingMore = false
    public private(set) var errorMessage: String?
    public private(set) var didFailLoadingMore = false
    public private(set) var loadedAt: Date?
    /// Only an explicit reload should send the viewport back to the top.
    public private(set) var replacementID = 0

    private var nextPageToken: String?
    private var consumedPageTokens: Set<String> = []
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    private var pendingRefreshCompletion: AsyncStream<Void>.Continuation?
    private var moreTask: Task<Void, Never>?
    private var hasAuth = false
    private var authGeneration: UInt64?
    private let api: any InnerTubeAPIProtocol

    /// Bound the work when continuation pages contain only duplicates.
    private nonisolated static let maxPagesPerContinuation = 3

    public init(api: any InnerTubeAPIProtocol) {
        self.api = api
    }

    public var hasMore: Bool { nextPageToken != nil }

    /// Regular videos in service order.
    public var regularVideos: [Video] { videos.filter { !$0.isShort } }
    /// Shorts returned inside Home, shown as YouTube's Shorts shelf.
    public var shorts: [Video] { videos.filter(\.isShort) }

    // MARK: Auth

    public func applyAuthSnapshot(_ snapshot: AuthSessionSnapshot) async {
        if let current = authGeneration, snapshot.generation <= current { return }
        authGeneration = snapshot.generation
        let signedIn = snapshot.accessToken != nil
        let changed = signedIn != hasAuth
        hasAuth = signedIn
        if changed { clear() }
        await api.applyAuthSnapshot(snapshot)
        guard authGeneration == snapshot.generation else { return }
        if loadedAt == nil && !isLoading { load() }
    }

    // MARK: Loading

    public func select(_ newChip: YouTubeHomeChip) {
        guard newChip != chip else { return }
        chip = newChip
        clear()
        load()
    }

    /// Starts a fresh first page. Keeps the current feed visible until the
    /// response arrives, then replaces it atomically.
    public func load() {
        startReload(scrollsToTop: true)
    }

    private func startReload(scrollsToTop: Bool, completion: AsyncStream<Void>.Continuation? = nil) {
        generation &+= 1
        let gen = generation
        loadTask?.cancel()
        pendingRefreshCompletion?.finish()
        pendingRefreshCompletion = completion
        moreTask?.cancel()
        isLoadingMore = false
        didFailLoadingMore = false
        errorMessage = nil
        isLoading = true
        let chip = chip
        let api = api
        loadTask = Task { [weak self] in
            defer { completion?.finish() }
            let result = await Self.fetchFirstPage(chip: chip, api: api)
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.pendingRefreshCompletion = nil
            self.isLoading = false
            switch result {
            case .success(let page):
                self.videos = Self.unique(page.videos)
                self.nextPageToken = page.nextPageToken
                self.consumedPageTokens = page.consumedTokens
                self.loadedAt = Date()
                if scrollsToTop { self.replacementID &+= 1 }
            case .failure:
                self.errorMessage = self.videos.isEmpty
                    ? "Не удалось загрузить ленту. Проверьте подключение."
                    : "Нет подключения к сети"
            }
        }
    }

    /// Keep the system spinner until this request completes or a newer one
    /// takes over, even if the superseded transport takes time to cancel.
    public func refresh() async {
        let (signal, completion) = AsyncStream<Void>.makeStream()
        startReload(scrollsToTop: true, completion: completion)
        var iterator = signal.makeAsyncIterator()
        _ = await iterator.next()
    }

    public func refreshIfStale(threshold: TimeInterval = 30 * 60, now: Date = Date()) {
        guard !isLoading, !isLoadingMore else { return }
        if loadedAt.map({ now.timeIntervalSince($0) > threshold }) ?? true {
            startReload(scrollsToTop: false)
        }
    }

    public func loadMore() {
        guard let token = nextPageToken, !isLoadingMore, !isLoading, chip == .all else { return }
        isLoadingMore = true
        didFailLoadingMore = false
        let gen = generation
        let api = api
        let known = Set(videos.map(\.id))
        let consumedTokens = consumedPageTokens
        moreTask = Task { [weak self] in
            do {
                let page = try await Self.fetchContinuation(
                    token: token, known: known, consumedTokens: consumedTokens, api: api
                )
                guard let self, !Task.isCancelled, gen == self.generation else { return }
                self.isLoadingMore = false
                var seen = Set(self.videos.map(\.id))
                self.videos += page.videos.filter { seen.insert($0.id).inserted }
                self.nextPageToken = page.nextPageToken
                self.consumedPageTokens = page.consumedTokens
            } catch {
                guard let self, !Task.isCancelled, gen == self.generation else { return }
                self.isLoadingMore = false
                self.didFailLoadingMore = true
            }
        }
    }

    public func remove(videoID: String) {
        videos.removeAll { $0.id == videoID }
    }

    private func clear() {
        generation &+= 1
        loadTask?.cancel()
        pendingRefreshCompletion?.finish()
        pendingRefreshCompletion = nil
        moreTask?.cancel()
        videos = []
        nextPageToken = nil
        consumedPageTokens = []
        loadedAt = nil
        errorMessage = nil
        isLoading = false
        isLoadingMore = false
        didFailLoadingMore = false
    }

    // MARK: Fetching

    private struct Page: Sendable {
        var videos: [Video]
        var nextPageToken: String?
        var consumedTokens: Set<String> = []
    }

    private nonisolated static func fetchFirstPage(
        chip: YouTubeHomeChip,
        api: any InnerTubeAPIProtocol
    ) async -> Result<Page, Error> {
        do {
            let raw: Page
            switch chip {
            case .all: raw = flatten(try await api.fetchHomeRows(continuationToken: nil))
            case .music: raw = page(try await api.fetchMusic())
            case .gaming: raw = page(try await api.fetchGaming())
            case .news: raw = page(try await api.fetchNews())
            case .live: raw = page(try await api.fetchLive())
            case .sports: raw = page(try await api.fetchSports())
            }
            try Task.checkCancellation()
            return .success(raw)
        } catch {
            return .failure(error)
        }
    }

    /// Advances past duplicate pages, bounded per request. Never
    /// reuses a consumed cursor, including one from an earlier pagination call.
    private nonisolated static func fetchContinuation(
        token: String,
        known: Set<String>,
        consumedTokens: Set<String>,
        api: any InnerTubeAPIProtocol
    ) async throws -> Page {
        var next: String? = token
        var seenVideos = known
        var seenTokens = consumedTokens
        for _ in 0..<maxPagesPerContinuation {
            try Task.checkCancellation()
            guard let current = next else { break }
            let rows = try await api.fetchHomeRows(continuationToken: current)
            try Task.checkCancellation()
            seenTokens.insert(current)
            let page = flatten(rows)
            next = page.nextPageToken.flatMap { seenTokens.contains($0) ? nil : $0 }
            let fresh = page.videos.filter { seenVideos.insert($0.id).inserted }
            if !fresh.isEmpty {
                return Page(videos: fresh, nextPageToken: next, consumedTokens: seenTokens)
            }
        }
        return Page(videos: [], nextPageToken: next, consumedTokens: seenTokens)
    }

    private nonisolated static func page(_ group: VideoGroup) -> Page {
        Page(videos: group.videos, nextPageToken: nil)
    }

    private nonisolated static func flatten(_ rows: [VideoGroup]) -> Page {
        Page(
            videos: unique(rows.flatMap(\.videos)),
            nextPageToken: rows.last(where: { $0.nextPageToken != nil })?.nextPageToken
        )
    }

    private nonisolated static func unique(_ videos: [Video]) -> [Video] {
        var seen = Set<String>()
        return videos.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }
}
