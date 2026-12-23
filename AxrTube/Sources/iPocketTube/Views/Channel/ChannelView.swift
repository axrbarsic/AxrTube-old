#if os(iOS)
import SwiftUI
import iPocketTubeCore

// MARK: - ChannelView
//
// Displays channel info, subscriber count and a grid of recent uploads.
// Mirrors the Android `ChannelFragment`.

// MARK: - ChannelFilter

private enum ChannelFilter: String, CaseIterable {
    case all    = "All"
    case shorts = "Shorts"
}

public struct ChannelView: View {
    public let channelId: String
    public let catalogContext: VideoCardCatalogContext
    @State private var vm = ChannelViewModel()
    @State private var channelDestination: ChannelDestination?
    @State private var filter: ChannelFilter = .all
    @State private var isFollowedLocally = false
    @Environment(SettingsStore.self) private var store
    @Environment(AuthService.self) private var auth
    @Environment(\.innerTubeAPI) private var api
    @Environment(PlayerRouter.self) private var playerRouter
    @State private var shortsLaunch: ShortsLaunch?

    public init(channelId: String, catalogContext: VideoCardCatalogContext) {
        self.channelId = channelId
        self.catalogContext = catalogContext
    }

    public var body: some View {
        Group {
            if vm.isLoading && vm.channel == nil {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("channel.view")
            } else {
                content
            }
        }
        .navigationTitle(vm.channel?.title ?? String(localized: "Channel", bundle: .module))
        .onAppear { vm.load(channelId: channelId) }
        .task(id: vm.channel?.id) {
            guard let id = vm.channel?.id else { return }
            isFollowedLocally = await LocalSubscriptionStore.shared.isFollowing(id)
        }
        .navigationDestination(item: $channelDestination) { dest in
            ChannelView(channelId: dest.channelId, catalogContext: catalogContext)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openChannel)) { note in
            guard let channelId = note.userInfo?["channelId"] as? String, !channelId.isEmpty else { return }
            channelDestination = ChannelDestination(channelId: channelId)
        }
        .fullScreenCover(item: $shortsLaunch) { launch in
            YTShortsPager(videos: launch.videos, startID: launch.startID, onClose: { shortsLaunch = nil })
                .ignoresSafeArea()
        }
        .toolbar {
            if let channel = vm.channel {
                ToolbarItem(placement: .topBarTrailing) {
                    let isExcluded = store.settings.sponsorBlockExcludedChannels[channel.id] != nil
                    Button {
                        iPocketTubeHaptics.shared.perform(.settingsToggle)
                        toggleSponsorBlockExclusion(for: channel)
                    } label: {
                        Label(
                            isExcluded ? "Включить SponsorBlock на канале" : "Отключить SponsorBlock на канале",
                            systemImage: isExcluded ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.minus"
                        )
                    }
                    .accessibilityIdentifier("channel.sponsorBlockButton")
                }
            }
        }
    }

    private var content: some View {
        ScrollView {
            // Only the rows/grid own lazy layout. An outer lazy stack estimates
            // the inner grid's height and can leave empty bands after reordering.
            VStack(alignment: .leading, spacing: 0) {
                // Channel header
                if let channel = vm.channel {
                    YTChannelHeader(channel: channel, isFollowedLocally: $isFollowedLocally)
                }

                // All / Shorts filter. When Shorts are hidden globally, the
                // dedicated route disappears too; a stale selection is reset below.
                if store.settings.showShorts {
                    YTChannelTabs(selection: Binding(
                        get: { filter == .all ? 0 : 1 },
                        set: { filter = $0 == 0 ? .all : .shorts }
                    ))
                }

                let filtered = filteredVideos
                if vm.error != nil && vm.channel == nil {
                    channelErrorState
                } else if filtered.isEmpty && !vm.isLoading {
                    channelEmptyState
                } else if filter == .shorts {
                    shortsGrid(filtered)
                } else {
                    videosGrid(filtered)
                }

                if vm.isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
        }
        .refreshable { vm.load(channelId: channelId) }
        .onChange(of: store.settings.showShorts) { _, showShorts in
            if !showShorts { filter = .all }
        }
        .accessibilityIdentifier("channel.view")
    }

    // MARK: - Filtered data

    private var filteredVideos: [Video] {
        switch filter {
        case .all:    return vm.videos.filter { !store.settings.hideShorts || !$0.isShort }
        case .shorts: return vm.videos.filter { $0.isShort }
        }
    }

    private var channelErrorState: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 44))
                .foregroundStyle(iPocketTubeVisualTokens.secondaryText)
            Text("Не удалось загрузить канал")
                .font(.headline)
            Button("Повторить") {
                iPocketTubeHaptics.shared.perform(.downloadRetry)
                vm.load(channelId: channelId)
            }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .accessibilityIdentifier("channel.error")
    }

    private var channelEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 44))
                .foregroundStyle(iPocketTubeVisualTokens.secondaryText)
            Text("На канале пока нет видео")
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .accessibilityIdentifier("channel.empty")
    }

    // MARK: - Grid layouts

    private func videosGrid(_ videos: [Video]) -> some View {
        let compact = usesCompactCards
        return Group {
            LazyVStack(spacing: 0) {
                ForEach(videos) { video in
                    YTVideoCard(video: video, style: compact ? .row : .large, onSelect: { selectVideo(video) })
                        .onAppear {
                            if video.id == vm.videos.last?.id { vm.loadMore() }
                        }
                }
            }
        }
    }

    private var usesCompactCards: Bool {
        VideoCardLayoutPolicy.variant(
            for: catalogContext,
            compactCards: store.settings.compactSearchCards
        ) == .compact
    }

    private func shortsGrid(_ videos: [Video]) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
        return LazyVGrid(columns: columns, spacing: 2) {
            ForEach(videos) { video in
                Button { selectShort(video, from: videos) } label: {
                    ThumbnailFillView(primaryURL: video.thumbnailURL, fallbackURLs: video.thumbnailFallbackURLs)
                        .aspectRatio(9 / 16, contentMode: .fill)
                        .background(YTColor.placeholder)
                        .clipped()
                        .overlay(alignment: .bottomLeading) {
                            if let views = video.viewCount {
                                Text(YouTubeMetaFormatter.views(views))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .shadow(radius: 2)
                                    .padding(6)
                            }
                        }
                }
                .buttonStyle(YTPressStyle())
                .onAppear { if video.id == vm.videos.last?.id { vm.loadMore() } }
            }
        }
        .accessibilityIdentifier("channel.videoGrid")
    }

    private func selectShort(_ video: Video, from videos: [Video]) {
        shortsLaunch = ShortsLaunch(videos: videos, startID: video.id)
    }

    private func selectVideo(_ video: Video) {
        iPocketTubeHaptics.shared.perform(.contentSelection)
        playerRouter.open(video: video, api: api)
    }

    private func toggleSponsorBlockExclusion(for channel: Channel) {
        if store.settings.sponsorBlockExcludedChannels[channel.id] != nil {
            store.settings.sponsorBlockExcludedChannels.removeValue(forKey: channel.id)
        } else {
            store.settings.sponsorBlockExcludedChannels[channel.id] = channel.title
        }
    }

}
#endif
