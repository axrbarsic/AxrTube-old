import Foundation
import Observation
import os

private let browseLog = ViewModelLogger(category: "Browse")

extension BrowseViewModel {
    private static var fetchTimeoutSeconds: TimeInterval {
        ProcessInfo.processInfo.arguments.contains("--uitesting-extended-fetch-timeout") ? 60 : 20
    }

    func fetchSection(_ section: BrowseSection, generation: UInt64, userInitiated: Bool) async {
        guard !Task.isCancelled, fetchGeneration == generation else { return }
        defer { if fetchGeneration == generation { isLoading = false } }
        browseLog.notice("Fetching section: \(section.title) (\(String(describing: section.type)))")
        do {
            // Guest subscriptions use bounded batches with individual URL timeouts.
            // A single deadline for all channels starves every batch after the first few.
            if section.type == .subscriptions, !hasAuthToken {
                try await fetchSectionBody(section, userInitiated: userInitiated)
                return
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.fetchSectionBody(section, userInitiated: userInitiated) }
                group.addTask {
                    try await Task.sleep(for: .seconds(Self.fetchTimeoutSeconds))
                    throw BrowseError.timeout
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            if !Task.isCancelled, fetchGeneration == generation, !(error is CancellationError) {
                let authSections: Set<BrowseSection.SectionType> = [.subscriptions, .history, .playlists, .channels]
                if let apiErr = error as? APIError,
                   case .httpError(let code) = apiErr,
                   (code == 401 || code == 403),
                   authSections.contains(section.type) {
                    isAuthRequired = true
                    browseLog.notice("Auth required for \(section.title) (HTTP \(code))")
                } else {
                    isAuthRequired = false
                    if case BrowseError.timeout = error {
                        browseLog.error("⏱ \(section.title) timed out after \(Int(Self.fetchTimeoutSeconds))s")
                    } else {
                        browseLog.error("❌ \(section.title) error: \(String(describing: error))")
                    }
                    self.error = error
                }
            }
        }
    }

    private func fetchSectionBody(_ section: BrowseSection, userInitiated: Bool) async throws {
        switch section.type {

            case .home:
                let rows = try await api.fetchHomeRows()
                if !Task.isCancelled {
                    if rows.flatMap({ $0.videos }).isEmpty {
                        isAuthRequired = true
                        let popular = try await api.search(query: "popular")
                        var deduped = popular
                        deduped.videos = deduplicated(popular.videos)
                        videoGroups = [deduped]
                    } else {
                        isAuthRequired = false
                        // Dedup within each row — YouTube can return the same video ID
                        // in multiple shelves of the initial home response.
                        var seen = Set<String>()
                        let dedupedRows = rows.map { row -> VideoGroup in
                            var copy = row
                            copy.videos = row.videos.filter { seen.insert($0.id).inserted }
                            return copy
                        }.filter { !$0.videos.isEmpty }
                        videoGroups = dedupedRows
                    }
                }

            case .recommended:
                // UI-testing injection: bypass the network fetch when
                // `--uitesting-inject-recommended-ids=<id1,id2,...>` is present.
                // Allows Recommended chip tests to run on unauthenticated parallel
                // simulator clones without auth or visitor-session dependency.
                if let arg = ProcessInfo.processInfo.arguments.first(where: {
                    $0.hasPrefix("--uitesting-inject-recommended-ids=")
                }) {
                    let raw = String(arg.dropFirst("--uitesting-inject-recommended-ids=".count))
                    let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
                    guard !ids.isEmpty, !Task.isCancelled else { break }
                    let videos = ids.map { Video(id: $0, title: $0, channelTitle: "Test Channel") }
                    isAuthRequired = false
                    recommendedUsesSearchFallback = false
                    videoGroups = [VideoGroup(title: "Recommended", videos: videos)]
                    break
                }
                let group = try await api.fetchHome()
                // Fetch Shorts in parallel: dedicated search + subs feed.
                // FEshorts browseId is deprecated (HTTP 400). The subs TV-browse
                // (tileRenderer, ustreamerConfig "GgIIBQ==") is the most reliable
                // source of many Shorts — mirrors HomeViewModel.homeShortsVideos.
                async let shortsFetch: VideoGroup? = try? api.fetchShorts()
                async let subsFetch: VideoGroup? = try? api.fetchSubscriptions()
                let (shortsGroup, subsGroup) = await (shortsFetch, subsFetch)
                if !Task.isCancelled {
                    let searchShorts = shortsGroup?.videos ?? []
                    let subsShorts   = (subsGroup?.videos ?? []).filter { $0.isShort }
                    let homeShorts   = group.videos.filter { $0.isShort }
                    var seen = Set<String>()
                    recommendedShortsVideos = (searchShorts + subsShorts + homeShorts)
                        .filter { seen.insert($0.id).inserted }
                    browseLog.notice("Recommended: \(recommendedShortsVideos.count) shorts (search=\(searchShorts.count) subs=\(subsShorts.count) home=\(homeShorts.count))")
                    if group.videos.isEmpty {
                        isAuthRequired = true
                        recommendedUsesSearchFallback = true
                        let popular = try await api.search(query: "popular")
                        browseLog.notice("Recommended: home feed empty, using search fallback (nextToken=\(popular.nextPageToken != nil))")
                        var deduped = popular
                        deduped.videos = deduplicated(popular.videos)
                        videoGroups = [deduped]
                    } else {
                        isAuthRequired = false
                        recommendedUsesSearchFallback = false
                        var deduped = group
                        deduped.videos = deduplicated(group.videos)
                        videoGroups = [deduped]
                    }
                }

            case .subscriptions:
                if hasAuthToken {
                    let group = try await api.fetchSubscriptions()
                    if !Task.isCancelled {
                        isAuthRequired = false
                        var deduped = group
                        deduped.videos = VideoPublicationSortPolicy.sorted(
                            deduplicated(group.videos),
                            for: .subscriptions
                        )
                        if deduped.nextPageToken?.isEmpty == true { deduped.nextPageToken = nil }
                        consumedSubscriptionTokens.removeAll()
                        videoGroups = deduped.videos.isEmpty && deduped.nextPageToken == nil ? [] : [deduped]
                    }
                } else {
                    let snapshot = try await LocalSubscriptionFeedService.shared.load(api: api, forceRefresh: userInitiated)
                    if !Task.isCancelled {
                        isAuthRequired = false
                        let deduped = VideoPublicationSortPolicy.sorted(
                            deduplicated(snapshot.videos),
                            for: .subscriptions
                        )
                        videoGroups = deduped.isEmpty ? [] : [VideoGroup(title: "Subscriptions", videos: deduped)]
                        if !snapshot.failures.isEmpty {
                            error = LocalSubscriptionRefreshFailure(failedChannels: snapshot.failures.count)
                        }
                    }
                }

            case .history:
                guard historyEnabled else {
                    if !Task.isCancelled { videoGroups = []; isAuthRequired = false }
                    return
                }
                let group = try await api.fetchHistory()
                if !Task.isCancelled {
                    isAuthRequired = group.videos.isEmpty
                    videoGroups = group.videos.isEmpty ? [] : [group]
                }

            case .playlists:
                let playlists = try await api.fetchUserPlaylists()
                if !Task.isCancelled {
                    isAuthRequired = playlists.isEmpty
                    // Convert PlaylistInfo list into a VideoGroup of placeholder videos
                    let videos = playlists.map { pl -> Video in
                        Video(id: pl.id, title: pl.title, channelTitle: pl.videoCount.map { "\($0) videos" } ?? "",
                              thumbnailURL: pl.thumbnailURL, playlistId: pl.id)
                    }
                    videoGroups = videos.isEmpty ? [] : [VideoGroup(title: "Playlists", videos: videos)]
                }

            case .channels:
                if hasAuthToken {
                    let channels = try await api.fetchSubscribedChannels()
                    browseLog.notice("channels fetch complete: \(channels.count) channels, isCancelled=\(Task.isCancelled)")
                    if !Task.isCancelled {
                        isAuthRequired = channels.isEmpty
                        let oldAvatars = userInitiated ? Dictionary(uniqueKeysWithValues:
                            subscribedChannels.compactMap { c in c.thumbnailURL.map { (c.id, $0) } }) : [:]
                        subscribedChannels = SubscribedChannelCatalogPolicy.sortedDeduplicated(channels).map { item in
                            var copy = item
                            if copy.thumbnailURL == nil { copy.thumbnailURL = oldAvatars[item.id] }
                            return copy
                        }
                        videoGroups = []
                        let chCount = subscribedChannels.count
                        let authReq = isAuthRequired
                        browseLog.notice("channels state set: subscribedChannels=\(chCount) isAuthRequired=\(authReq)")
                        // Background-enrich avatars — the guide/params approaches yield no thumbnails;
                        // fetch each channel's About tab concurrently to get the avatar URL.
                        if !subscribedChannels.isEmpty {
                            enrichTask?.cancel()
                            enrichTask = Task { await self.enrichChannelAvatars() }
                        }
                    }
                } else {
                    let localChannels = await LocalSubscriptionStore.shared.allChannelsSortedBySubscriptionDate()
                    browseLog.notice("channels (local): \(localChannels.count) followed channels sorted by subscription date, isCancelled=\(Task.isCancelled)")
                    if !Task.isCancelled {
                        isAuthRequired = false
                        subscribedChannels = SubscribedChannelCatalogPolicy.sortedDeduplicated(
                            localChannels.map { $0.toChannel() }
                        )
                        videoGroups = []
                    }
                }

            case .shorts:
                let group = try await api.fetchShorts()
                if !Task.isCancelled { videoGroups = group.videos.isEmpty ? [] : [group] }

            case .music:
                let group = try await api.fetchMusic()
                if !Task.isCancelled { videoGroups = [group] }

            case .gaming:
                let group = try await api.fetchGaming()
                if !Task.isCancelled { videoGroups = [group] }

            case .news:
                let group = try await api.fetchNews()
                if !Task.isCancelled { videoGroups = [group] }

            case .live:
                let group = try await api.fetchLive()
                if !Task.isCancelled { videoGroups = [group] }

            case .sports:
                let group = try await api.fetchSports()
                if !Task.isCancelled { videoGroups = [group] }

            case .settings:
                break
            }
            if !Task.isCancelled {
                schedulePublicationPolicy(for: section.type)
                if error == nil { loadedAt = Date() }
            }
    }
}
