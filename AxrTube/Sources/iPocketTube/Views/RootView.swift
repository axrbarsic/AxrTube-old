import SwiftUI
import iPocketTubeCore
#if os(iOS)
@preconcurrency import Translation
#endif

// MARK: - RootView
//
// Entry point that decides whether to show the main tab UI or the
// sign-in screen.  On macOS it uses a sidebar-based navigation.

public struct RootView: View {
    @Environment(AuthService.self) private var auth
    @Environment(SettingsStore.self) private var store
    @Environment(BrowseViewModel.self) private var browseVM
    @Environment(\.innerTubeAPI) private var api
    #if os(iOS)
    @Environment(PlayerStateStore.self) private var playerState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var sceneColorScheme
    #endif
    @State private var saved = SavedStreamService.shared
    @State private var downloadToast: String?

    public init() {}

    public var body: some View {
        Group {
            #if os(tvOS)
            MainTVTabView()
            #elseif os(macOS)
            MainSidebarView()
            #else
            MainTabView()
            #endif
        }
        .iPocketTubeScreenSurface()
        #if os(iOS)
        .foregroundColor(store.settings.appearance == .matrix ? YTColor.matrixBodyText : nil)
        .preferredColorScheme(store.settings.appearance.colorScheme)
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            store.pinLegacyPhoneAppearance(systemScheme: sceneColorScheme)
        }
        .onChange(of: store.settings.appearance, initial: true) { _, appearance in
            YTTheme.shared.setMatrixEnabled(appearance == .matrix)
        }
        #else
        .preferredColorScheme(store.settings.themeName.colorScheme)
        #endif
        #if !os(tvOS)
        .onChange(of: saved.notice) { _, message in
            guard let message else { return }
            downloadToast = message
            saved.notice = nil
        }
        .toast(message: $downloadToast, duration: 4, bottomPadding: 100)
        #endif
        #if !os(tvOS)
        .task {
            saved.start(api: api, settings: { store.settings }, auth: { auth.authSnapshot })
        }
        #endif
        #if os(iOS)
        .task { WebCommentAuth.shared.start() }
        .onChange(of: auth.authSnapshot) { _, _ in
            SavedStreamService.shared.authenticationChanged()
        }
        .onChange(of: store.settings.combatMode, initial: true) { old, active in
            if old != active {
                downloadToast = active ? "Боевой режим: только звук" : "Боевой режим выключен"
            }
        }
        .task(id: store.settings.combatMode) {
            await SavedStreamService.shared.reconcileTrafficMode()
        }
        .task(id: store.settings.offlineStorageLimitMB) {
            await HLSCachingProxy.shared.setCacheCeiling(megabytes: store.settings.offlineStorageLimitMB)
        }
        // Deep link is handled by MainTabView.onChange(of: browseVM.deepLinkedVideo)
        // which calls playerRouter.open(video:api:). No landscapePlayerCover needed here.
        #endif
    }

}

// MARK: - AppSection

enum AppSection: String, CaseIterable, Identifiable {
    case home      = "Home"
    case search    = "Search"
    case library   = "Library"
    case settings  = "Settings"

    static var allCases: [AppSection] {
        [.home, .search, .library, .settings]
    }

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .home:     return String(localized: "Home", bundle: .module)
        case .search:   return String(localized: "Search", bundle: .module)
        case .library:  return String(localized: "Media Library", bundle: .module)
        case .settings: return String(localized: "Settings", bundle: .module)
        }
    }

    var icon: String {
        switch self {
        case .home:     return AppSymbol.home
        case .search:   return AppSymbol.search
        case .library:  return AppSymbol.library
        case .settings: return AppSymbol.settings
        }
    }

    @MainActor @ViewBuilder
    func destination(api: InnerTubeAPI) -> some View {
        switch self {
        case .home:     HomeView(api: api)
        case .search:   SearchView()
        case .library:  LibraryView()
        case .settings: SettingsView()
        }
    }
}

// MARK: - MainTabView  (iOS / iPadOS)

struct MainTabView: View {
    @State private var searchVM = SearchViewModel()
    #if os(iOS)
    @Environment(SettingsStore.self) private var store
    @State private var selectedTab: YTTab = .home
    /// Bumped to open search on the selected tab (e.g. from an empty-state CTA).
    @State private var searchRequest = 0
    #else
    @State private var selectedTab: AppSection = .search
    #endif
    @Environment(\.innerTubeAPI) private var api
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(PlayerStateStore.self) private var playerState
    @Environment(TOSPlayerStateStore.self) private var tosState
    @Environment(PlayerRouter.self) private var playerRouter
    @Environment(BrowseViewModel.self) private var browseVM
    @State private var showSrcSwapSpike = false
    #endif

    var body: some View {
        #if os(iOS)
        // Observe each request so UIKit is notified when playback state changes.
        let fullScreenRequest = playerState.playerCoverRequest
        let tosFullScreenRequest = tosState.playerCoverRequest
        #endif
        TabView(selection: Binding(
            get: { selectedTab },
            set: { newValue in
                #if os(iOS)
                let newValue = newValue.resolved(hideShorts: !store.settings.showShorts)
                #endif
                guard newValue != selectedTab else { return }
                iPocketTubeHaptics.shared.perform(.tabSelection)
                selectedTab = newValue
            }
        )) {
            #if os(iOS)
            ForEach(YTTab.visible(hideShorts: !store.settings.showShorts)) { tab in
                NavigationStack {
                    YTTabRoot(tab: tab, isSelected: tab == selectedTab, searchRequest: tab == selectedTab ? $searchRequest : .constant(0))
                }
                .tabItem { Label(tab.title, systemImage: tab.icon) }
                .tag(tab)
                .accessibilityIdentifier("tab.\(tab.rawValue)")
            }
            #else
            ForEach(AppSection.allCases) { section in
                NavigationStack { section.destination(api: api) }
                    .tabItem { Label(section.localizedTitle, systemImage: section.icon) }
                    .tag(section)
                    .accessibilityIdentifier("tab.\(section.rawValue.lowercased())")
            }
            #endif
        }
        #if os(iOS)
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
        #endif
        .environment(searchVM)
        .onReceive(NotificationCenter.default.publisher(for: .navigateToSearch)) { _ in
            #if os(iOS)
            searchRequest += 1
            #else
            if selectedTab != .search {
                iPocketTubeHaptics.shared.perform(.tabSelection)
            }
            selectedTab = .search
            #endif
        }
        #if os(iOS)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showsCompactNowPlayingAccessory)
        .translationTask(playerState.vm.russianTranscriptTranslation.configuration) { session in
            await playerState.vm.russianTranscriptTranslation.prepareTranslation(using: session)
        }
        .landscapePlayerCover(request: fullScreenRequest, dismissStore: playerState) { request in
            if case let .native(id) = request.id {
                PlayerView(video: request.video, api: api, presentationRequestID: id)
            }
        }
        // TOS player full-screen cover — presented when tosState.presentation == .fullScreen.
        .landscapePlayerCover(request: tosFullScreenRequest, dismissStore: tosState) { request in
            TOSPlayerView(video: request.video, api: api) {
                // Fatal IFrame error (embedding disabled / not found) — mark this
                // video so PlayerRouter routes it to AVPlayer (and any future taps
                // on the same video), then re-open it through the router.
                tosState.markFallback(videoId: request.video.id)
                playerRouter.open(video: request.video, api: api)
            }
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
               playerState.presentation == .hidden, tosState.presentation == .hidden {
                Button {
                    browseVM.deepLinkedVideo = Video(id: id, title: "", channelTitle: "")
                } label: {
                    Color.clear.frame(width: 44, height: 44)
                }
                .accessibilityIdentifier("uitesting.reopenDeeplinkVideoButton")
            }
        }
        .fullScreenCover(isPresented: $showSrcSwapSpike) {
            ShortsEmbedSrcSwapSpikeView()
        }
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("--uitesting-shorts-srcswap-spike") {
                showSrcSwapSpike = true
            }
        }
        #endif
    }

    #if os(iOS)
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
        playerState.presentation == .miniPlayer || tosState.presentation == .miniPlayer
    }

    @ViewBuilder private var globalMiniPlayer: some View {
        if showsCompactNowPlayingAccessory, playerState.presentation == .miniPlayer {
            MiniPlayerView {
                iPocketTubeHaptics.shared.perform(.contentSelection)
                playerState.expand()
            }
                .transition(.opacity)
        } else if showsCompactNowPlayingAccessory, tosState.presentation == .miniPlayer {
            TOSMiniPlayerView()
                .transition(.opacity)
        }
    }
    #endif
}

// MARK: - MainTVTabView  (tvOS)
// Top-bar TabView is the Apple-recommended navigation pattern for Apple TV.
// Each tab contains a NavigationStack so drill-down is available within each section.

#if os(tvOS)
struct MainTVTabView: View {
    @State private var searchVM = SearchViewModel()
    @State private var selectedTab: AppSection = .home
    @Environment(\.innerTubeAPI) private var api

    var body: some View {
        TabView(selection: $selectedTab) {
            ForEach(AppSection.allCases) { section in
                NavigationStack { section.destination(api: api) }
                    .tabItem {
                        Label(section.localizedTitle, systemImage: section.icon)
                    }
                    .tag(section)
            }
        }
        .environment(searchVM)
    }
}
#endif

// MARK: - MainSidebarView  (macOS)

struct MainSidebarView: View {
    @Environment(AuthService.self) private var auth
    @Environment(BrowseViewModel.self) private var browseVM
    @Environment(SettingsStore.self) private var store
    @Environment(\.innerTubeAPI) private var api
    @State private var searchVM = SearchViewModel()

    @State private var selectedSection: AppSection? = .home
    /// Set when the IFrame player hits a fatal embed error on the current video so we
    /// drop through to the standard PlayerView for that video only. Cleared when the
    /// video changes.
    @State private var tosPlayerFallbackVideoId: String? = nil

    var body: some View {
        @Bindable var browseVM = browseVM
        ZStack {
            NavigationSplitView {
                List(AppSection.allCases, selection: $selectedSection) { section in
                    Label(section.localizedTitle, systemImage: section.icon)
                        .tag(section)
                }
                .navigationTitle("AxrTube")
                if auth.isSignedIn {
                    Divider()
                    HStack {
                        GatedAsyncImage(url: auth.accountAvatarURL) { img in img.resizable() } placeholder: { Color.gray }
                            .frame(width: 28, height: 28)
                            .clipShape(Circle())
                        Text(auth.accountName ?? "Account")
                            .font(.subheadline)
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
            } detail: {
                NavigationStack { (selectedSection ?? .home).destination(api: api) }
            }
            .environment(searchVM)

            // Full-window player overlay — avoids macOS sheet coordinate issues that
            // prevent XCUITest click events from reaching controls inside a popover window.
            if let video = browseVM.deepLinkedVideo {
#if os(macOS)
                let shouldUseTOS = store.settings.useTOSPlayerOnMac
                                   && tosPlayerFallbackVideoId != video.id
                if shouldUseTOS {
                    // TOS-compliant IFrame player experiment (macOS only, opt-in).
                    // Falls back to the standard PlayerView on embedding-disabled videos.
                    TOSPlayerView(video: video, api: api) {
                        // Mark this video ID so the guard above drops to PlayerView.
                        tosPlayerFallbackVideoId = video.id
                    }
                    .environment(store)
                    .environment(auth)
                    .environment(browseVM)
                    .ignoresSafeArea()
                } else {
                    PlayerView(video: video, api: api)
                        .environment(store)
                        .environment(auth)
                        .environment(browseVM)
                        .ignoresSafeArea()
                }
#else
                PlayerView(video: video, api: api)
                    .environment(store)
                    .environment(auth)
                    .environment(browseVM)
                    .ignoresSafeArea()
#endif
            }
        }
        // When a different video is opened, clear the per-video fallback guard so
        // the next video gets a fresh attempt through the TOS player.
        .onChange(of: browseVM.deepLinkedVideo?.id) { _, newId in
            if newId != tosPlayerFallbackVideoId {
                tosPlayerFallbackVideoId = nil
            }
        }
    }
}
