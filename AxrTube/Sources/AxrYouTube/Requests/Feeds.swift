import Foundation

/// Главная, подписки, история, разделы, поиск.
extension InnerTubeAPI {
    /// Страница `id` или её продолжение. Личные страницы открывает телевизионный клиент:
    /// вход по коду с экрана действует только для него.
    func browse(
        _ id: String, after next: String?, as client: ClientProfile = .tv, host: ClientProfile.Host? = nil,
        params: String? = nil, visitor: String? = nil, for purpose: TrafficPurpose = .catalog
    ) async throws -> JSON {
        var body: [String: Any] = next.map { ["continuation": $0] } ?? ["browseId": id]
        if next == nil { body["params"] = params }
        body["visitorData"] = visitor
        let signature: Signature = client.host == .api && host == nil ? .account(authToken) : .none
        return try await send(Call(endpoint: "browse", client: client, signature: signature, purpose: purpose, host: host, body: body))
    }

    /// Без входа отвечает сайт, со входом телевизионный клиент.
    var personalClient: ClientProfile { authToken == nil ? .web : .tv }

    // MARK: Главная

    private func home(after next: String?) async throws -> JSON {
        let response = try await browse("FEwhat_to_watch", after: next, as: personalClient, visitor: visitorData)
        rememberVisitor(response)
        return response
    }

    @discardableResult
    func rememberVisitor(_ response: JSON) -> Bool {
        guard let visitor = response["responseContext", "visitorData"].string, !visitor.isEmpty else { return false }
        visitorData = visitor
        return true
    }

    public func fetchHome(continuationToken: String? = nil) async throws -> VideoGroup {
        FeedReader.page(try await home(after: continuationToken), title: BrowseSection.SectionType.home.defaultTitle)
    }

    public func fetchHomeRows(continuationToken: String? = nil) async throws -> [VideoGroup] {
        FeedReader.shelves(try await home(after: continuationToken))
    }

    // MARK: Личное

    /// Порядок роликов оставляем как у YouTube: иначе новые страницы вклинивались бы
    /// между уже показанными роликами.
    public func fetchSubscriptions(continuationToken: String? = nil) async throws -> VideoGroup {
        FeedReader.page(try await browse("FEsubscriptions", after: continuationToken), title: "Subscriptions")
    }

    public func fetchHistory(continuationToken: String? = nil) async throws -> VideoGroup {
        FeedReader.page(try await browse("FEhistory", after: continuationToken), title: "History")
    }

    public func fetchSubscribedChannels() async throws -> [Channel] {
        let guide = try await send(Call(endpoint: "guide", client: .tv, signature: .account(authToken)))
        let channels = ChannelReader.guide(guide)
        return channels.isEmpty ? ChannelReader.authors(try await browse("FEsubscriptions", after: nil)) : channels
    }

    // MARK: Разделы

    /// Страница раздела, а если YouTube её не отдал — поиск по названию раздела.
    private func section(_ id: String, title: String, orSearch query: String) async throws -> VideoGroup {
        if let response = try? await browse(id, after: nil, host: .site) {
            let page = FeedReader.page(response, title: title)
            if !page.videos.isEmpty { return page }
        }
        return try await search(query: query)
    }

    public func fetchMusic() async throws -> VideoGroup {
        try await section("FEmusic_home", title: "Music", orSearch: "music")
    }

    public func fetchGaming() async throws -> VideoGroup {
        try await section("FEgaming", title: "Gaming", orSearch: "gaming")
    }

    public func fetchLive() async throws -> VideoGroup {
        try await section("FElive_home", title: "Live", orSearch: "live stream")
    }

    public func fetchSports() async throws -> VideoGroup {
        try await section("FEsportsau", title: "Sports", orSearch: "sports")
    }

    /// Своей страницы у новостей нет.
    public func fetchNews() async throws -> VideoGroup { try await search(query: "news today") }

    // MARK: Shorts

    /// Ленту Shorts YouTube закрыл для всех клиентов, остался поиск по метке.
    public func fetchShorts() async throws -> VideoGroup { try await shorts(after: nil) }

    public func fetchShortsMore(continuationToken: String) async throws -> VideoGroup {
        try await shorts(after: continuationToken)
    }

    private func shorts(after next: String?) async throws -> VideoGroup {
        var page = try await search(query: "#shorts", continuationToken: next, filter: SearchFilter(duration: .short))
        page.title = "Shorts"
        // Поиск редко помечает Shorts, но фильтр уже отобрал короткие ролики.
        page.videos = page.videos.filter { $0.isShort || ($0.duration ?? .infinity) <= 180 }.map {
            var video = $0
            video.isShort = true
            return video
        }
        return page
    }

    // MARK: Поиск

    /// Язык подписей и порядок выдачи; сами ролики по языку не отбираются.
    private static let searchLanguage = ["hl": "ru", "gl": "RU"]

    public func search(
        query: String, continuationToken: String? = nil, filter: SearchFilter = .default
    ) async throws -> VideoGroup {
        var body: [String: Any] = continuationToken.map { ["continuation": $0] } ?? ["query": query]
        if continuationToken == nil { body["params"] = filter.encodedParams() }
        let context = ClientProfile.web.context(language: Self.searchLanguage)
        return FeedReader.page(try await send(Call(endpoint: "search", context: context, body: body)), title: "Search: \(query)")
    }

    public func searchChannels(query: String, limit: Int = 3) async throws -> [Channel] {
        let results = try await send(Call(endpoint: "search", body: ["query": query]))
        return Array(ChannelReader.found(results).prefix(limit))
    }

    public func fetchSearchSuggestions(query: String) async throws -> [String] {
        // Без `oe` ответ приходит в старой кодировке, и русские подсказки не читаются.
        let parameters = ["client": "youtube", "ds": "yt", "oe": "utf-8", "q": query].merging(Self.searchLanguage) { $1 }
        var link = URLComponents(string: "https://suggestqueries-clients6.youtube.com/complete/search")
        link?.queryItems = parameters.sorted { $0.key < $1.key }.map(URLQueryItem.init)
        guard let url = link?.url, let answer = try await page(url, for: .catalog) else { return [] }
        return SuggestionReader.suggestions(answer)
    }
}
