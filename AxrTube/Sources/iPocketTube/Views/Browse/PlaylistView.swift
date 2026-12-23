#if os(iOS)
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
    @State private var channelDestination: ChannelDestination?
    @Environment(PlayerRouter.self) private var playerRouter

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
            }
        }
        .task(id: playlistId) {
            vm.load(playlistId: playlistId)
        }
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
                        YTVideoCard(video: video, style: .row, currentPlaylistId: playlistId,
                                    onSelect: { selectVideo(video, from: displayed) })
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                        Divider().padding(.horizontal)
                    }
                    if vm.isLoading {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(displayed, id: \.playlistIndex) { video in
                        YTVideoCard(video: video, style: .row, currentPlaylistId: playlistId,
                                    onSelect: { selectVideo(video, from: displayed) })
                            .onAppear { vm.loadMoreIfNeeded(lastVideo: video) }
                    }
                }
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
            playerRouter.open(video: item, api: api)
        }
    }

    private var usesCompactCards: Bool {
        VideoCardLayoutPolicy.variant(
            for: catalogContext,
            compactCards: store.settings.compactSearchCards
        ) == .compact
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
#endif
