import Foundation
import Observation
import os

private let browseLog = ViewModelLogger(category: "Browse")

// MARK: - BrowseError

public enum BrowseError: LocalizedError {
    case timeout

    public var errorDescription: String? {
        switch self {
        case .timeout:
            return "The feed took too long to load. Check your connection and try again."
        }
    }
}

// MARK: - BrowseViewModel
//
// Drives the main browse screen.  Mirrors the Android `BrowsePresenter`.

@MainActor
@Observable
public final class BrowseViewModel {

    // MARK: - State

    public private(set) var sections: [BrowseSection] = BrowseSection.defaultSections
    public private(set) var currentSection: BrowseSection = BrowseSection.defaultSections[0]
    public internal(set) var videoGroups: [VideoGroup] = []
    /// Populated when the current section is `.channels`; empty for all other sections.
    public internal(set) var subscribedChannels: [Channel] = []
    public internal(set) var isLoading: Bool = false
    /// True while a pagination (loadMore) request is in flight. Distinct from `isLoading`,
    /// which covers the initial/refresh fetch. Keeping these separate prevents the preload
    /// cache work that follows the initial fetch from blocking subsequent loadMore calls.
    public private(set) var isLoadingMore: Bool = false
    public var error: Error?
    /// True when the current section requires authentication and the user is not signed in.
    public internal(set) var isAuthRequired: Bool = false
    /// Shorts fetched from FEshorts for the Recommended section.
    /// Always empty for all other sections.
    public internal(set) var recommendedShortsVideos: [Video] = []
    /// Timestamp of the last successful content fetch for the current section.
    /// Used to detect stale feeds after the app returns from background.
    public internal(set) var loadedAt: Date? = nil
    /// A video to open immediately via deeplink / URL interception.
    /// Cleared by the UI after the player is presented.
    public var deepLinkedVideo: Video?

    // MARK: - Dependencies

    let api: any InnerTubeAPIProtocol
    private var fetchTask: Task<Void, Never>?
    var fetchGeneration: UInt64 = 0
    var enrichTask: Task<Void, Never>?
    var publicationTask: Task<Void, Never>?
    /// When `false`, the History section returns empty content rather than fetching from YouTube.
    var historyEnabled: Bool = true
    /// Counts consecutive pages fetched for the Shorts chip that produced 0 new unique videos
    /// (all results were already in the list). After 3 consecutive empty pages we clear the
    /// nextPageToken so the scroll-trigger sentinel cannot loop forever on a sparse result set.
    var consecutiveEmptyShortPages: Int = 0
    var consumedSubscriptionTokens = Set<String>()
    /// True when the Recommended section fell back to a `/search?q=popular` result
    /// because the unauthenticated `/browse` home feed returned 0 videos.
    /// In this mode, pagination must also go through `/search` (not `/browse`).
    var recommendedUsesSearchFallback: Bool = false
    /// True when a non-nil auth token has been set via updateAuthToken(_:).
    /// Used to select between the authenticated YouTube endpoints and the local RSS feed path.
    var hasAuthToken: Bool = false
    private var authSnapshotGeneration: UInt64?
    @ObservationIgnored private var hideObserverTasks: [Task<Void, Never>] = []

    public init(api: any InnerTubeAPIProtocol = InnerTubeAPI(), initialSection: BrowseSection? = nil, historyEnabled: Bool = true) {
        self.api = api
        self.historyEnabled = historyEnabled
        if let initial = initialSection {
            // Ensure the initial section appears in the picker list.
            if !sections.contains(initial) {
                sections = [initial] + sections
            }
            currentSection = initial
        }
        observeFeedHideNotifications()
    }

    deinit {
        hideObserverTasks.forEach { $0.cancel() }
    }

    // MARK: - Feed hide handling

    private func observeFeedHideNotifications() {
        hideObserverTasks.append(Task { [weak self] in
            for await note in NotificationCenter.default.notifications(named: .hideVideoFromFeed) {
                guard let self else { return }
                guard let videoId = note.userInfo?["videoId"] as? String else { continue }
                self.removeVideo(id: videoId)
            }
        })
        hideObserverTasks.append(Task { [weak self] in
            for await note in NotificationCenter.default.notifications(named: .hideChannelFromFeed) {
                guard let self else { return }
                guard let channelId = note.userInfo?["channelId"] as? String else { continue }
                self.removeChannel(id: channelId)
            }
        })
    }

    public func removeVideo(id: String) {
        for i in videoGroups.indices {
            videoGroups[i].videos.removeAll { $0.id == id }
        }
    }

    public func removeChannel(id: String) {
        for i in videoGroups.indices {
            videoGroups[i].videos.removeAll { $0.channelId == id }
        }
    }

    // MARK: - Section selection

    public func select(section: BrowseSection) {
        guard section != currentSection else {
            browseLog.notice("select: already on section \(section.title) — ignored")
            return
        }
        let fromTitle = currentSection.title
        browseLog.notice("select: switching to \(section.title) from \(fromTitle)")
        currentSection = section
        loadContent(for: section, refresh: true, source: "select")
    }

    /// Reloads the given section unconditionally, bypassing the same-section guard in `select`.
    /// Use this to retry a failed/empty fetch or to recover from an observation gap.
    public func reload(section: BrowseSection) {
        browseLog.notice("reload: forcing refresh of \(section.title)")
        let sameSection = currentSection == section
        currentSection = section
        startLoad(for: section, refresh: true, source: "reload", request: sameSection ? .manual : .replace)
    }

    /// Rebuilds the visible sections list from settings.
    /// Call this when AppSettings.enabledSections changes.
    public func configureSections(_ enabledTypes: [BrowseSection.SectionType]) {
        let allSections = BrowseSection.allSections
        let ordered = enabledTypes.compactMap { type in allSections.first { $0.type == type } }
        sections = ordered.isEmpty ? BrowseSection.defaultSections : ordered
        // If current section is no longer in the list, switch to first
        if !sections.contains(currentSection), let first = sections.first {
            currentSection = first
        }
    }

    // MARK: - Loading

    private enum CatalogueRequest { case replace, revalidate, manual }

    public func loadContent(for section: BrowseSection? = nil, refresh: Bool = false, source: String = "unknown") {
        startLoad(for: section, refresh: refresh, source: source, request: .replace)
    }

    private func startLoad(for section: BrowseSection?, refresh: Bool, source: String, request: CatalogueRequest) {
        let target = section ?? currentSection
        if target.type == .history && !historyEnabled {
            resetAuthBoundContent()
            return
        }
        fetchTask?.cancel()
        fetchTask = nil
        fetchGeneration &+= 1
        isLoadingMore = false
        error = nil
        let chCount = subscribedChannels.count
        let vCount = videoGroups.flatMap(\.videos).count
        let loading = isLoading
        browseLog.notice("loadContent source=\(source) section=\(target.title) refresh=\(refresh) channels=\(chCount) videos=\(vCount) loading=\(loading)")
        if refresh {
            // Preserve only a refresh of the same catalogue, never an
            // account/section transition. A temporary outage must not empty the screen.
            let keepVisible = request != .replace && currentSection == target
                && (target.type == .subscriptions || target.type == .channels)
            if !keepVisible {
                videoGroups = []
                subscribedChannels = []
                consumedSubscriptionTokens.removeAll()
                loadedAt = nil
            }
            recommendedShortsVideos = []
            consecutiveEmptyShortPages = 0
            enrichTask?.cancel()
            enrichTask = nil
            publicationTask?.cancel()
            publicationTask = nil
        }
        // UI-testing synchronous inject: when `--uitesting-inject-recommended-ids=<ids>`
        // is present and the target section is `.recommended`, populate videoGroups
        // immediately on the main actor without an async fetch. This avoids race
        // conditions between the Task scheduling / cancellation and the view update.
        if target.type == .recommended,
           let arg = ProcessInfo.processInfo.arguments.first(where: {
               $0.hasPrefix("--uitesting-inject-recommended-ids=")
           }) {
            let raw = String(arg.dropFirst("--uitesting-inject-recommended-ids=".count))
            let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            if !ids.isEmpty {
                isAuthRequired = false
                recommendedUsesSearchFallback = false
                isLoading = false
                // Use .row layout (eager HStack inside ScrollView(.horizontal)) so all cards
                // are always rendered in the accessibility tree on iOS 26. LazyVGrid (.grid)
                // uses lazy rendering and its items do not appear in the XCTest accessibility tree.
                // Create 5 rows so the vertical scroll view has enough content for scroll-position
                // tests to swipe and move rows off-screen.
                videoGroups = (0..<5).map { rowIdx in
                    let rowVideos = ids.enumerated().map { i, id in
                        Video(id: rowIdx == 0 ? id : "\(id)-\(rowIdx)",
                              title: id, channelTitle: "Test Channel")
                    }
                    return VideoGroup(title: rowIdx == 0 ? "Recommended" : nil,
                                      videos: rowVideos, layout: .row)
                }
                browseLog.notice("UI-testing inject: populated \(ids.count) recommended videos synchronously")
                return
            }
        }
        isLoading = true
        let generation = fetchGeneration
        fetchTask = Task { await fetchSection(target, generation: generation, userInitiated: request == .manual) }
    }

    public func refreshContent(for section: BrowseSection? = nil, source: String = "refreshContent") async {
        startLoad(for: section, refresh: true, source: source, request: .manual)
        await fetchTask?.value
    }

    /// Join the current page request and its separately scheduled metadata/sort
    /// publication. Ordinary browsing still shows the first available snapshot.
    func waitForCurrentPublication() async {
        await fetchTask?.value
        await publicationTask?.value
    }

    public var hasNextPage: Bool { videoGroups.last?.nextPageToken != nil }

    public var canLoadMore: Bool {
        !isLoading && !isLoadingMore && videoGroups.last?.nextPageToken != nil
            && (currentSection.type != .history || historyEnabled)
    }

    public func loadMore() {
        guard canLoadMore else { return }
        isLoadingMore = true
        error = nil
        let generation = fetchGeneration
        let section = currentSection
        fetchTask = Task {
            defer { if self.fetchGeneration == generation { self.isLoadingMore = false } }
            await fetchNextPage(for: section)
        }
    }

    public func loadMoreIfNeeded(lastVideo: Video) {
        // Use `contains` instead of `==` on the raw last video: when "Hide Shorts" is on,
        // the caller's last visible video may not be the raw last video (the raw last video
        // might be a Short that was filtered out). The user has reached the end of filtered
        // content as long as their last visible video appears anywhere in the last raw group.
        guard let lastGroup = videoGroups.last,
              lastGroup.videos.contains(where: { $0.id == lastVideo.id }),
              canLoadMore
        else {
            let hasToken = videoGroups.last?.nextPageToken != nil
            let lastVideoInGroup = videoGroups.last?.videos.contains(where: { $0.id == lastVideo.id }) == true
            browseLog.notice("loadMore skipped: section=\(currentSection.title) isLoading=\(isLoading) isLoadingMore=\(isLoadingMore) hasToken=\(hasToken) lastVideoMatch=\(lastVideoInGroup)")
            return
        }
        browseLog.notice("loadMore triggered: section=\(currentSection.title) currentCount=\(videoGroups.first?.videos.count ?? 0)")
        loadMore()
    }

    /// Refreshes the current section's feed if the last successful fetch was more than
    /// `threshold` seconds ago (default 15 min). No-op while a fetch is already in flight.
    public func refreshIfStale(threshold: TimeInterval = 15 * 60) {
        // В боевом режиме раздел загружается, когда пользователь его открывает.
        guard !isLoading, PlaybackPolicy.current.allows(.refresh) else { return }
        let age = loadedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        guard age > threshold else { return }
        let ageDesc = age.isFinite ? "\(Int(age))s" : "never loaded"
        browseLog.notice("refreshIfStale: age=\(ageDesc) > threshold=\(Int(threshold))s — refreshing \(currentSection.title)")
        startLoad(for: currentSection, refresh: true, source: "refreshIfStale", request: .revalidate)
    }

    /// Update whether history is enabled. If currently on the history section, reloads it.
    public func updateHistoryEnabled(_ enabled: Bool) {
        guard historyEnabled != enabled else { return }
        historyEnabled = enabled
        if currentSection.type == .history {
            loadContent(refresh: true, source: "updateHistoryEnabled")
        }
    }

    // MARK: - Auth

    /// Triggers a content reload when auth state changes.
    /// Sets the token on the API first so that the fetch always runs authenticated.
    public func updateAuthToken(_ token: String?) async {
        guard authSnapshotGeneration == nil else { return }
        let wasAuthenticated = hasAuthToken
        hasAuthToken = token != nil
        await api.setAuthToken(token)
        if token != nil {
            // Signed in — reload everything
            loadContent(refresh: true, source: "updateAuthToken")
        } else if wasAuthenticated {
            // Signed out — reload auth-gated sections to show local content instead
            let authSections: Set<BrowseSection.SectionType> = [.subscriptions, .channels]
            if authSections.contains(currentSection.type) {
                loadContent(refresh: true, source: "updateAuthToken.signOut")
            }
        }
    }

    public func applyAuthSnapshot(_ snapshot: AuthSessionSnapshot) async {
        if let current = authSnapshotGeneration, snapshot.generation <= current { return }
        authSnapshotGeneration = snapshot.generation
        let wasAuthenticated = hasAuthToken
        hasAuthToken = snapshot.accessToken != nil
        if wasAuthenticated, snapshot.accessToken == nil {
            resetAuthBoundContent()
        }
        await api.applyAuthSnapshot(snapshot)
        guard !Task.isCancelled, authSnapshotGeneration == snapshot.generation else { return }
        if snapshot.accessToken != nil, !wasAuthenticated {
            loadContent(refresh: true, source: "applyAuthSnapshot.signIn")
        } else if snapshot.accessToken == nil, wasAuthenticated {
            let authSections: Set<BrowseSection.SectionType> = [.subscriptions, .channels]
            if authSections.contains(currentSection.type) {
                loadContent(refresh: true, source: "applyAuthSnapshot.signOut")
            }
        }
    }

    private func resetAuthBoundContent() {
        fetchGeneration &+= 1
        error = nil
        fetchTask?.cancel()
        fetchTask = nil
        enrichTask?.cancel()
        enrichTask = nil
        publicationTask?.cancel()
        publicationTask = nil
        videoGroups = []
        subscribedChannels = []
        consumedSubscriptionTokens.removeAll()
        recommendedShortsVideos = []
        loadedAt = nil
        isLoading = false
        isLoadingMore = false
        isAuthRequired = false
    }
}
