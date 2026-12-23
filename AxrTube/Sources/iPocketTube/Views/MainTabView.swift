#if os(iOS)
import SwiftUI
import iPocketTubeCore
@preconcurrency import Translation

// MARK: - MainTabView  (iOS / iPadOS)

struct MainTabView: View {
    @State private var searchVM = SearchViewModel()
    @Environment(SettingsStore.self) private var store
    @State private var selectedTab: YTTab = .home
    /// Bumped to open search on the selected tab (e.g. from an empty-state CTA).
    @State private var searchRequest = 0
    @Environment(\.innerTubeAPI) private var api
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PlayerStateStore.self) private var playerState
    @Environment(PlayerRouter.self) private var playerRouter
    @Environment(BrowseViewModel.self) private var browseVM

    var body: some View {
        // Observe each request so UIKit is notified when playback state changes.
        let fullScreenRequest = playerState.playerCoverRequest
        TabView(selection: Binding(
            get: { selectedTab },
            set: { newValue in
                let newValue = newValue.resolved(hideShorts: !store.settings.showShorts)
                guard newValue != selectedTab else { return }
                iPocketTubeHaptics.shared.perform(.tabSelection)
                selectedTab = newValue
            }
        )) {
            ForEach(YTTab.visible(hideShorts: !store.settings.showShorts)) { tab in
                NavigationStack {
                    YTTabRoot(tab: tab, isSelected: tab == selectedTab, searchRequest: tab == selectedTab ? $searchRequest : .constant(0))
                }
                .tabItem { Label(tab.title, systemImage: tab.icon) }
                .tag(tab)
                .accessibilityIdentifier("tab.\(tab.rawValue)")
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if showsCompactNowPlayingAccessory { globalMiniPlayer }
                pwaTabBar
            }
            .background((selectedTab == .shorts ? Color.black : YTColor.background).ignoresSafeArea(edges: .bottom))
        }
        .onChange(of: !store.settings.showShorts) { _, hidden in
            selectedTab = selectedTab.resolved(hideShorts: hidden)
        }
        .environment(searchVM)
        .onReceive(NotificationCenter.default.publisher(for: .navigateToSearch)) { _ in
            searchRequest += 1
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showsCompactNowPlayingAccessory)
        .translationTask(playerState.vm.russianTranscriptTranslation.configuration) { session in
            await playerState.vm.russianTranscriptTranslation.prepareTranslation(using: session)
        }
        .landscapePlayerCover(request: fullScreenRequest, dismissStore: playerState) { request in
            PlayerView(video: request.video, api: api, presentationRequestID: request.id)
        }
        .onChange(of: browseVM.deepLinkedVideo) { _, video in
            guard let video else { return }
            playerRouter.open(video: video, api: api)
            browseVM.deepLinkedVideo = nil
        }
        // UI-testing only: invisible button that re-opens the deeplink video in the
        // same session after stop() so testSecondOpenAfterStopPlays can verify the fix.
        // Uses the same browseVM.deepLinkedVideo path as the production deeplink, so
        // the full playerRouter.open() code path is exercised.
        .overlay(alignment: .bottomLeading) {
            let isUITesting = ProcessInfo.processInfo.arguments.contains("--uitesting")
            let deeplinkArg = ProcessInfo.processInfo.arguments
                .first(where: { $0.hasPrefix("--uitesting-deeplink-video=") })
            let deeplinkID: String? = deeplinkArg.map {
                let id = String($0.dropFirst("--uitesting-deeplink-video=".count))
                return id.isEmpty ? nil : id
            } ?? nil
            if isUITesting, let id = deeplinkID,
               playerState.presentation == .hidden {
                Button {
                    browseVM.deepLinkedVideo = Video(id: id, title: "", channelTitle: "")
                } label: {
                    Color.clear.frame(width: 44, height: 44)
                }
                .accessibilityIdentifier("uitesting.reopenDeeplinkVideoButton")
            }
        }
    }

    /// Flat, equally spaced YouTube tab bar (not system glass tabs).
    private var pwaTabBar: some View {
        VStack(spacing: 0) {
            Rectangle().fill(YTColor.divider).frame(height: 0.5)
            HStack(spacing: 0) {
                ForEach(YTTab.visible(hideShorts: !store.settings.showShorts)) { tab in
                    Button {
                        guard selectedTab != tab else {
                            // YouTube: re-tapping the open tab scrolls to top, then refreshes.
                            NotificationCenter.default.post(name: .ytTabReselected, object: tab.rawValue)
                            return
                        }
                        iPocketTubeHaptics.shared.perform(.tabSelection)
                        selectedTab = tab
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.icon(selected: selectedTab == tab))
                                .font(.system(size: 22))
                                .frame(height: 26)
                            Text(tab.title).font(.system(size: 10, weight: selectedTab == tab ? .medium : .regular))
                        }
                        .foregroundStyle(selectedTab == .shorts ? Color.white : YTColor.primaryText)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.title)
                    .accessibilityAddTraits(selectedTab == tab ? [.isSelected] : [])
                    .accessibilityIdentifier("tab.\(tab.rawValue)")
                }
            }
        }
        .background(selectedTab == .shorts ? Color.black : YTColor.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("navigation.pwaTabs")
    }

    /// YouTube keeps the mini player above the tab bar on every tab.
    private var showsCompactNowPlayingAccessory: Bool {
        playerState.presentation == .miniPlayer
    }

    @ViewBuilder private var globalMiniPlayer: some View {
        if showsCompactNowPlayingAccessory {
            MiniPlayerView {
                iPocketTubeHaptics.shared.perform(.contentSelection)
                playerState.expand()
            }
                .transition(.opacity)
        }
    }
}
#endif
