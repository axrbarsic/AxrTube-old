#if os(iOS)
import SwiftUI
import iPocketTubeCore

/// One InnerTube browse feed (subscriptions, history, playlists, Shorts)
/// rendered with YouTube cards. Each instance owns its view model so tabs
/// keep independent scroll positions and loading state.
struct YTFeedView: View {
    let type: BrowseSection.SectionType
    let requiresSignIn: Bool

    @State private var vm: BrowseViewModel
    @State private var selectedPlaylist: Video?
    @State private var showSignIn = false
    @Environment(AuthService.self) private var auth
    @Environment(SettingsStore.self) private var store
    @Environment(PlayerRouter.self) private var playerRouter
    @Environment(\.innerTubeAPI) private var api

    init(type: BrowseSection.SectionType, requiresSignIn: Bool, api: InnerTubeAPI) {
        self.type = type
        self.requiresSignIn = requiresSignIn
        _vm = State(initialValue: BrowseViewModel(api: api, initialSection: BrowseSection(type: type)))
    }

    private struct Request: Equatable {
        let auth: AuthSessionSnapshot
        let historyAllowed: Bool
    }

    private var historyAllowed: Bool { type != .history || store.settings.historyState == .enabled }
    private var request: Request { Request(auth: auth.authSnapshot, historyAllowed: historyAllowed) }
    private var section: BrowseSection { BrowseSection(type: type) }

    var body: some View {
        let displayed = videos
        Group {
            if !historyAllowed {
                ContentUnavailableView("История отключена", systemImage: "clock")
            } else if requiresSignIn && !auth.isSignedIn {
                YTSignInPrompt(showSignIn: $showSignIn)
            } else {
                ScrollView {
                    if vm.isLoading && displayed.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                    if !displayed.isEmpty {
                        VideoGridSection(
                            videos: displayed,
                            onSelect: select,
                            loadMore: { if let last = displayed.last { vm.loadMoreIfNeeded(lastVideo: last) } },
                            catalogContext: .mediaLibrary
                        )
                    }
                    if vm.error != nil {
                        YTFeedMessage(title: "Не удалось загрузить список", actionTitle: "Повторить") {
                            Task { await vm.refreshContent(for: section, source: "yt-feed.retry") }
                        }
                    } else if displayed.isEmpty && !vm.isLoading {
                        if vm.canLoadMore {
                            YTFeedMessage(title: "На этой странице ничего нет", actionTitle: "Загрузить ещё", action: vm.loadMore)
                        } else {
                            YTFeedMessage(title: "Здесь пока ничего нет", actionTitle: "Обновить") {
                                Task { await vm.refreshContent(for: section, source: "yt-feed.empty") }
                            }
                        }
                    }
                }
                .refreshable { await vm.refreshContent(for: section, source: "yt-feed.refresh") }
            }
        }
        .background(YTColor.background)
        .navigationDestination(item: $selectedPlaylist) { stub in
            PlaylistView(playlistId: stub.id, playlistTitle: stub.title, api: api, catalogContext: .mediaLibrary)
        }
        .sheet(isPresented: $showSignIn) { SignInView() }
        .task(id: request) {
            let context = request
            let canRead = context.historyAllowed && (!requiresSignIn || context.auth.isSignedIn)
            if type == .history && !canRead { vm.updateHistoryEnabled(false) }
            await vm.applyAuthSnapshot(context.auth)
            guard !Task.isCancelled, context == request, canRead else { return }
            if type == .history { vm.updateHistoryEnabled(true) }
            if vm.videoGroups.isEmpty && !vm.isLoading && vm.error == nil {
                vm.loadContent(for: section, source: "yt-feed")
            }
        }
    }

    private var videos: [Video] {
        let all = vm.videoGroups.flatMap(\.videos)
        return type == .shorts ? all : FeedCatalogPolicy.visibleVideos(all, showShorts: store.settings.showShorts)
    }

    private func select(_ video: Video) {
        if video.playlistId == video.id {
            selectedPlaylist = video
        } else {
            playerRouter.open(video: video, api: api)
        }
    }
}

/// YouTube's signed-out placeholder for account-bound tabs.
struct YTSignInPrompt: View {
    @Binding var showSignIn: Bool

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(YTColor.secondaryText)
            Text("Войдите в аккаунт")
                .font(.headline)
                .foregroundStyle(YTColor.primaryText)
            Text("Здесь появятся ваши подписки, история и плейлисты.")
                .font(.subheadline)
                .foregroundStyle(YTColor.secondaryText)
                .multilineTextAlignment(.center)
            Button("Войти") { showSignIn = true }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .foregroundStyle(YTColor.accent)
                .overlay(Capsule().stroke(YTColor.divider))
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
