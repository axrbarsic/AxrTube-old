import SwiftUI
import iPocketTubeCore

// MARK: - PlaylistView
//
// Shows the videos inside a user playlist.
// Mirrors the Android `PlaylistFragment`.

public struct PlaylistView: View {
    public let playlistId: String
    public let playlistTitle: String
    public let catalogContext: VideoCardCatalogContext

    @Environment(AuthService.self) private var auth
    @Environment(SettingsStore.self) private var store
    @Environment(\.innerTubeAPI) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var vm: PlaylistViewModel
    @State private var selectedVideo: Video?
    @State private var channelDestination: ChannelDestination?
    #if os(iOS)
    @Environment(PlayerRouter.self) private var playerRouter
    #endif

    public init(
        playlistId: String,
        playlistTitle: String,
        api: InnerTubeAPI,
        catalogContext: VideoCardCatalogContext
    ) {
        self.playlistId = playlistId
        self.playlistTitle = playlistTitle
        self.catalogContext = catalogContext
        _vm = State(initialValue: PlaylistViewModel(api: api))
    }

    public var body: some View {
        let displayed = displayVideos
        Group {
            if vm.isLoading && displayed.isEmpty {
                ProgressView("Загрузка…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayed.isEmpty && !vm.canLoadMore && vm.error == nil {
                emptyState
            } else {
                content(displayed)
            }
        }
        .navigationTitle(playlistTitle)
        .toolbar {
            if playlistId == CurrentQueueStore.playlistID {
                #if os(iOS) || os(tvOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        Task {
                            await CurrentQueueStore.shared.clear()
                            dismiss()
                        }
                    } label: {
                        Label("Очистить очередь", systemImage: "trash")
                    }
                }
                #else
                ToolbarItem {
                    Button(role: .destructive) {
                        Task {
                            await CurrentQueueStore.shared.clear()
                            dismiss()
                        }
                    } label: {
                        Label("Очистить очередь", systemImage: "trash")
                    }
                }
                #endif
            }
        }
        .task(id: playlistId) {
            vm.load(playlistId: playlistId)
        }
        #if os(tvOS)
        .navigationDestination(item: $selectedVideo) { video in
            PlayerView(video: video, api: api)
        }
        #endif
        .navigationDestination(item: $channelDestination) { dest in
            ChannelView(channelId: dest.channelId, catalogContext: catalogContext)
        }
        .onReceive(NotificationCenter.default.publisher(for: .openChannel)) { note in
            guard let channelId = note.userInfo?["channelId"] as? String, !channelId.isEmpty else { return }
            channelDestination = ChannelDestination(channelId: channelId)
        }
    }

    private func content(_ displayed: [Video]) -> some View {
        ScrollView {
            if usesCompactCards {

                LazyVStack(spacing: 0) {
                    ForEach(displayed, id: \.playlistIndex) { video in
                        #if os(tvOS)
                        VideoCardView(video: video, compact: true, currentPlaylistId: playlistId, onSelect: { selectVideo(video, from: displayed) })
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                            .accessibilityIdentifier("video.card.\(video.id)")
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                        #elseif os(iOS)
                        YTVideoCard(video: video, style: .row, currentPlaylistId: playlistId,
                                    onSelect: { selectVideo(video, from: displayed) })
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                        #else
                        VideoCardView(
                            video: video,
                            compact: true,
                            currentPlaylistId: playlistId,
                            onSelect: { selectVideo(video, from: displayed) }
                        )
                            .padding(.horizontal)
                            .padding(.vertical, 6)
                            .accessibilityIdentifier("video.card.\(video.id)")
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                        #endif
                        Divider().padding(.horizontal)
                    }
                    if vm.isLoading {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                }
            } else {
                #if os(tvOS)
                let columnCount = 4
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(stride(from: 0, to: displayed.count, by: columnCount)), id: \.self) { startIdx in
                        let rowVideos = Array(displayed[startIdx..<min(startIdx + columnCount, displayed.count)])
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(rowVideos, id: \.playlistIndex) { video in
                                VideoCardView(video: video, compact: false, currentPlaylistId: playlistId, onSelect: { selectVideo(video, from: displayed) })
                                    .frame(maxWidth: .infinity)
                                    .accessibilityIdentifier("video.card.\(video.id)")
                            }
                            let remainder = columnCount - rowVideos.count
                            if remainder > 0 {
                                ForEach(0..<remainder, id: \.self) { _ in
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                        }
                        .onAppear {
                            if let last = rowVideos.last { vm.loadMoreIfNeeded(lastVideo: last) }
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                #elseif os(iOS)
                LazyVStack(spacing: 0) {
                    ForEach(displayed, id: \.playlistIndex) { video in
                        YTVideoCard(video: video, style: .row, currentPlaylistId: playlistId,
                                    onSelect: { selectVideo(video, from: displayed) })
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                    }
                }
                #else
                LazyVGrid(columns: videoGridColumns, spacing: videoGridRowSpacing) {
                    ForEach(displayed, id: \.playlistIndex) { video in
                        VideoCardView(
                            video: video,
                            compact: false,
                            currentPlaylistId: playlistId,
                            onSelect: { selectVideo(video, from: displayed) }
                        )
                            .accessibilityIdentifier("video.card.\(video.id)")
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                #endif
                if vm.isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
            if vm.error != nil {
                VStack(spacing: 8) {
                    Text("Не удалось загрузить плейлист")
                    Button("Повторить") {
                        if vm.canLoadMore { vm.loadMore() } else { vm.load(playlistId: playlistId, refresh: true) }
                    }
                }
                .padding()
            } else if vm.canLoadMore {
                Button("Загрузить ещё", action: vm.loadMore)
                    .padding()
                    .accessibilityIdentifier("playlistView.loadMore")
            }
        }
        .accessibilityIdentifier("playlistView.feed")
        .refreshable { await vm.refresh(playlistId: playlistId) }
    }

    private var displayVideos: [Video] {
        vm.videos.filter { !store.settings.hideShorts || !$0.isShort }
    }

    private func selectVideo(_ video: Video, from displayed: [Video]) {
        iPocketTubeHaptics.shared.perform(.contentSelection)
        #if os(iOS) || os(tvOS)
        Task { @MainActor in
            let item: Video
            if playlistId == CurrentQueueStore.playlistID {
                // The queue may contain Shorts that are hidden in this list.
                // Play by the existing slot; never overwrite it with this subset.
                if let index = video.playlistIndex,
                   let queued = await CurrentQueueStore.shared.videoAt(index: index),
                   queued.id == video.id {
                    item = queued
                } else {
                    var detached = video
                    detached.playlistId = nil
                    detached.playlistIndex = nil
                    item = detached
                }
            } else if let index = PlaylistSelectionPolicy.visibleIndex(of: video, in: displayed) {
                item = await CurrentQueueStore.shared.replaceAll(with: displayed, selecting: index) ?? video
            } else {
                item = video
            }
            #if os(iOS)
            playerRouter.open(video: item, api: api)
            #else
            selectedVideo = item
            #endif
        }
        #else
        selectedVideo = video
        #endif
    }

    private var usesCompactCards: Bool {
        #if os(iOS)
        VideoCardLayoutPolicy.variant(
            for: catalogContext,
            compactCards: store.settings.compactSearchCards
        ) == .compact
        #else
        store.settings.compactThumbnails
        #endif
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: AppSymbol.stackLayers)
                .font(.system(size: 60))
                .foregroundStyle(.secondary)
            Text("В этом плейлисте нет видео")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
