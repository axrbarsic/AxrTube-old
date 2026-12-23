import Foundation
import Observation
import os

private let browseLog = ViewModelLogger(category: "Browse")

extension BrowseViewModel {
    func fetchNextPage(for section: BrowseSection, autoChainDepth: Int = 0) async {
        guard !Task.isCancelled, section.type != .history || historyEnabled else { return }
        guard let token = videoGroups.last?.nextPageToken else {
            browseLog.notice("fetchNextPage: no token for section=\(section.title) — skipping")
            return
        }
        browseLog.notice("fetchNextPage start: section=\(section.title) token=\(token.prefix(20))…")
        do {
            switch section.type {
            case .home:
                let newRows = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchHomeRows(continuationToken: token)
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    // Deduplicate new rows against all videos already in the feed.
                    // YouTube continuation responses occasionally re-include videos
                    // from earlier pages, causing blank cells in the grid.
                    let existingIds = Set(videoGroups.flatMap(\.videos).map(\.id))
                    var seenInPage = existingIds
                    let filteredRows = newRows.map { row -> VideoGroup in
                        var copy = row
                        copy.videos = row.videos.filter { seenInPage.insert($0.id).inserted }
                        return copy
                    }.filter { !$0.videos.isEmpty }
                    let count = filteredRows.flatMap(\.videos).count
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(count) nextToken=\(newRows.last?.nextPageToken != nil)")
                    videoGroups.append(contentsOf: filteredRows)
                }
            case .recommended:
                if recommendedUsesSearchFallback {
                    browseLog.notice("fetchNextPage: Recommended using search fallback path")
                    let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                        try await api.search(query: "popular", continuationToken: token, filter: .default)
                    }
                    if Task.isCancelled {
                        browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                    } else {
                        browseLog.notice("fetchNextPage success (search fallback): section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                        mergeIntoFirstGroup(group)
                    }
                } else {
                    let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                        try await api.fetchHome(continuationToken: token)
                    }
                    if Task.isCancelled {
                        browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                    } else {
                        browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                        mergeIntoFirstGroup(group)
                    }
                }
            case .subscriptions:
                var group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchSubscriptions(continuationToken: token)
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                    // Append new videos at the bottom without re-sorting. Re-sorting the
                    // already-rendered feed after every page reorders visible rows mid-scroll,
                    // which is jarring. The initial load (loadContent) sorts once before
                    // anything is on screen; subsequent pages are simply appended in the
                    // order the API returns them.
                    consumedSubscriptionTokens.insert(token)
                    if let next = group.nextPageToken, next.isEmpty || consumedSubscriptionTokens.contains(next) {
                        group.nextPageToken = nil
                    }
                    mergeIntoFirstGroup(group)
                }
            case .history:
                let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchHistory(continuationToken: token)
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                    mergeIntoFirstGroup(group)
                    // Auto-chain: when every video on this page is a Short, the view's
                    // .onAppear sentinel won't re-fire (the visible filtered list doesn't
                    // grow). Immediately fetch the next page so history keeps loading.
                    if autoChainDepth < 5,
                       group.videos.allSatisfy(\.isShort),
                       group.nextPageToken != nil {
                        browseLog.notice("fetchNextPage auto-chain (all-Shorts page): section=\(section.title) depth=\(autoChainDepth)")
                        await fetchNextPage(for: section, autoChainDepth: autoChainDepth + 1)
                    }
                }
            case .channels:
                break  // channel list doesn't paginate via videoGroups
            case .shorts:
                let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchShortsMore(continuationToken: token)
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    let before = videoGroups.first?.videos.count ?? 0
                    mergeIntoFirstGroup(group)
                    let after = videoGroups.first?.videos.count ?? 0
                    let added = after - before
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(added) nextToken=\(group.nextPageToken != nil)")
                    if added == 0 {
                        consecutiveEmptyShortPages += 1
                        browseLog.notice("fetchNextPage: Shorts empty page #\(consecutiveEmptyShortPages)")
                        if consecutiveEmptyShortPages >= 3 {
                            // API is cycling through already-seen or empty results.
                            // Clear the token so the scroll-trigger sentinel stops looping.
                            browseLog.notice("fetchNextPage: clearing Shorts token after \(consecutiveEmptyShortPages) consecutive empty pages")
                            videoGroups[0].nextPageToken = nil
                            consecutiveEmptyShortPages = 0
                        }
                    } else {
                        consecutiveEmptyShortPages = 0
                    }
                }
            case .music:
                let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchMusic()
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                    mergeIntoFirstGroup(group)
                }
            case .gaming:
                let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchGaming()
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                    mergeIntoFirstGroup(group)
                }
            case .news:
                let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchNews()
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                    mergeIntoFirstGroup(group)
                }
            case .live:
                let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchLive()
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                    mergeIntoFirstGroup(group)
                }
            case .sports:
                let group = try await retryWithBackoff(label: "BrowseVM[\(section.title)]") {
                    try await api.fetchSports()
                }
                if Task.isCancelled {
                    browseLog.notice("fetchNextPage cancelled: section=\(section.title)")
                } else {
                    browseLog.notice("fetchNextPage success: section=\(section.title) newVideos=\(group.videos.count) nextToken=\(group.nextPageToken != nil)")
                    mergeIntoFirstGroup(group)
                }
            default:
                break
            }
            if !Task.isCancelled {
                schedulePublicationPolicy(for: section.type)
            }
        } catch {
            if !Task.isCancelled {
                browseLog.error("fetchNextPage failed: section=\(section.title) error=\(String(describing: error))")
                self.error = error
            }
        }
    }

    /// Appends `group.videos` into `videoGroups[0]` and updates its pagination token.
    /// Falls back to inserting `group` as a new group if none exist yet.
    private func mergeIntoFirstGroup(_ group: VideoGroup) {
        if videoGroups.isEmpty {
            videoGroups.append(group)
        } else {
            // Use a growing set so duplicate IDs within group.videos itself
            // (same video appearing twice in one page) are also caught.
            var seenIds = Set(videoGroups[0].videos.map(\.id))
            let newVideos = group.videos.filter { seenIds.insert($0.id).inserted }
            videoGroups[0].videos.append(contentsOf: newVideos)
            videoGroups[0].nextPageToken = group.nextPageToken
        }
    }

    private func publicationRoute(for type: BrowseSection.SectionType) -> VideoListRoute? {
        switch type {
        case .home: .home
        case .recommended: .recommended
        case .subscriptions: .subscriptions
        case .history: .history
        case .playlists, .channels, .shorts, .music, .news, .gaming, .live, .sports, .settings: nil
        }
    }

    /// Enrich missing exact dates with bounded requests and commit one batch,
    /// then apply the same newest-first policy to every feed group.
    private func applyPublicationPolicy(for type: BrowseSection.SectionType) async {
        guard let route = publicationRoute(for: type), !videoGroups.isEmpty else { return }
        let snapshot = videoGroups.flatMap(\.videos)
        let expectedIDs = videoGroups.map { $0.videos.map(\.id) }
        let enriched = await VideoPublicationDateEnricher.shared.enrich(snapshot) { [api] id in
            try? await api.fetchExactPublicationDate(videoId: id)
        }
        guard !Task.isCancelled,
              currentSection.type == type,
              videoGroups.map({ $0.videos.map(\.id) }) == expectedIDs else { return }
        let metadata = VideoPublicationSortPolicy.metadataByVideoID(enriched)
        videoGroups = videoGroups.map { group in
            var copy = group
            let patched = group.videos.map { video -> Video in
                guard let source = metadata[video.id] else { return video }
                return VideoPublicationSortPolicy.mergingPublicationMetadata(base: video, candidate: source)
            }
            copy.videos = VideoPublicationSortPolicy.sorted(patched, for: route)
            return copy
        }
        if type == .recommended {
            let enrichedShorts = await VideoPublicationDateEnricher.shared.enrich(recommendedShortsVideos) { [api] id in
                try? await api.fetchExactPublicationDate(videoId: id)
            }
            guard !Task.isCancelled, currentSection.type == type else { return }
            recommendedShortsVideos = VideoPublicationSortPolicy.sorted(enrichedShorts, for: .recommended)
        }
    }

    func schedulePublicationPolicy(for type: BrowseSection.SectionType) {
        guard publicationRoute(for: type) != nil else { return }
        publicationTask?.cancel()
        publicationTask = Task { [weak self] in
            await self?.applyPublicationPolicy(for: type)
        }
    }

    /// Returns `videos` with duplicate IDs removed, preserving first-occurrence order.
    func deduplicated(_ videos: [Video]) -> [Video] {
        var seen = Set<String>()
        return videos.filter { seen.insert($0.id).inserted }
    }

    /// Concurrently fetches the avatar thumbnail URL for each subscribed channel and
    /// patches it into `subscribedChannels` as results arrive.
    ///
    /// The TV subscription feed only returns video tiles (no channel avatars), so we
    /// fetch each channel's About tab to get the avatar URL. Requests are fired
    /// concurrently. The task is cancelled automatically when the user leaves the
    /// Channels section (enrichTask?.cancel() in loadContent).
    func enrichChannelAvatars() async {
        let snapshot = subscribedChannels
        guard !snapshot.isEmpty, PlaybackPolicy.current.allows(.artwork) else { return }
        let missing = snapshot.filter { $0.thumbnailURL == nil }
        guard !missing.isEmpty else { return }
        browseLog.notice("enrichChannelAvatars: fetching avatars for \(missing.count) channels")

        let apiRef = api
        let indexByID: [String: Int] = Dictionary(
            uniqueKeysWithValues: snapshot.enumerated().map { ($1.id, $0) }
        )

        await withTaskGroup(of: (String, URL?).self) { group in
            var next = 0
            func enqueueAvatar() {
                let channelId = missing[next].id
                next += 1
                group.addTask {
                    let url = try? await apiRef.fetchChannelThumbnailURL(channelId: channelId)
                    return (channelId, url)
                }
            }
            for _ in 0..<min(LocalSubscriptionFeedService.concurrentChannels, missing.count) { enqueueAvatar() }
            for await (channelId, thumbURL) in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                if next < missing.count { enqueueAvatar() }
                guard let thumbURL,
                      let idx = indexByID[channelId],
                      idx < self.subscribedChannels.count, self.subscribedChannels[idx].id == channelId
                else { continue }
                self.subscribedChannels[idx].thumbnailURL = thumbURL
            }
        }

        let finalCount = self.subscribedChannels.filter { $0.thumbnailURL != nil }.count
        let total = self.subscribedChannels.count
        browseLog.notice("enrichChannelAvatars done: \(finalCount)/\(total) have avatars")
    }
}
