import SwiftUI
import iPocketTube
import iPocketTubeCore
import os

/// Unified entry point for iOS, iPadOS and macOS.
@main
struct AppEntry: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    @State private var api: InnerTubeAPI
    @State private var authService: AuthService
    @State private var browseViewModel: BrowseViewModel
    @State private var settingsStore: SettingsStore
    @State private var playerStateStore: PlayerStateStore
    @State private var playerRouter: PlayerRouter
    @State private var deepLinkLaunchArgConsumed = false
    @State private var pendingVideoArgConsumed = false
    @State private var channelDeepLinkConsumed = false
    @State private var queueInjectConsumed = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var shareIntentCoordinator: ShareIntentCoordinator

    init() {
        PlaybackMetricsMonitor.start()
        let settingsStore = SettingsStore()
        let api = InnerTubeAPI()
        _api             = State(initialValue: api)
        let authService = AuthService()
        _authService = State(initialValue: authService)
        _browseViewModel = State(initialValue: BrowseViewModel(api: api))
        _settingsStore   = State(initialValue: settingsStore)
        let playerStateStore = PlayerStateStore(api: api, settingsStore: settingsStore)
        _playerStateStore    = State(initialValue: playerStateStore)
        let playerRouter = PlayerRouter(
            playerState: playerStateStore,
            settingsStore: settingsStore,
            api: api
        )
        _playerRouter = State(initialValue: playerRouter)
        _shareIntentCoordinator = State(initialValue: ShareIntentCoordinator(
            api: api,
            auth: authService,
            openVideo: { video in playerRouter.open(video: video, api: api) }
        ))

        // --uitesting-force-stream-method=<method>: restricts the source search to a
        // single named stream-fetching client.  Written here (main thread, before any
        // concurrent work) so the nonisolated(unsafe) static is safe to read later.
        if let arg = ProcessInfo.processInfo.arguments
                .first(where: { $0.hasPrefix("--uitesting-force-stream-method=") }) {
            let method = String(arg.dropFirst("--uitesting-force-stream-method=".count))
            if !method.isEmpty {
                StreamMethodProbeSupport.forcedStreamMethod = method
            }
        }
    }

    #if DEBUG
    private var isDynamicIslandGalleryTesting: Bool {
        ProcessInfo.processInfo.arguments.contains("--uitesting-dynamic-island-gallery")
    }

    private var transcriptBookSmokeLanguage: String? {
        ProcessInfo.processInfo.arguments
            .first(where: { $0.hasPrefix("--uitesting-transcript-book=") })
            .map { String($0.dropFirst("--uitesting-transcript-book=".count)) }
    }
    #endif

    /// When launched with `--uitesting-enable-shorts`, ensure the Shorts section
    /// is present in `enabledSections` so Shorts chip tests can run without
    /// requiring the user to manually toggle it in Settings.
    private func enableShortsIfNeeded() {
        guard ProcessInfo.processInfo.arguments.contains("--uitesting-enable-shorts") else { return }
        if !settingsStore.settings.enabledSections.contains(.shorts) {
            let ordered = BrowseSection.allSections
                .filter { settingsStore.settings.enabledSections.contains($0.type) || $0.type == .shorts }
                .map(\.type)
            settingsStore.settings.enabledSections = ordered
        }
    }

    /// When launched with `--uitesting-sign-out`, clears the in-memory auth session
    /// so UI tests can verify signed-out UI on a simulator with a real account stored
    /// in the keychain. Keychain credentials are preserved and will be used again on
    /// the next cold start — this only affects the current app launch.
    private func signOutIfNeeded() async {
        guard ProcessInfo.processInfo.arguments.contains("--uitesting-sign-out") else { return }
        await authService.clearSession()
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let transcriptBookSmokeLanguage {
                TranscriptBookSmokeView(languageCode: transcriptBookSmokeLanguage)
                    .environment(playerRouter)
            } else if isDynamicIslandGalleryTesting {
                DynamicIslandModeGallery()
            } else {
                mainRootView
            }
            #else
            mainRootView
            #endif
        }
    }

    private var mainRootView: some View {
        RootView()
                    .environment(authService)
                    .environment(browseViewModel)
                    .environment(settingsStore)
                    .environment(\.innerTubeAPI, api)
                    .environment(playerStateStore)
                    .environment(playerRouter)
                    .task(id: authService.authSnapshot) {
                        let snapshot = authService.authSnapshot
                        playerStateStore.vm.applyAuthSnapshot(snapshot)
                        await api.applyAuthSnapshot(snapshot)
                        await browseViewModel.applyAuthSnapshot(snapshot)
                        shareIntentCoordinator.authDidChange()
                    }
                    .onChange(of: authService.gaiaId) { _, _ in
                        shareIntentCoordinator.authDidChange()
                    }
                    .onChange(of: settingsStore.settings.enabledSections) { _, newSections in
                        browseViewModel.configureSections(newSections)
                    }
                    .onChange(of: settingsStore.settings.historyState, initial: true) { _, newState in
                        browseViewModel.updateHistoryEnabled(newState == .enabled)
                    }
                    .onChange(of: settingsStore.settings.perDeviceRecommendationsEnabled) { _, enabled in
                        Task {
                            if !enabled { await api.resetVisitorData() }
                            browseViewModel.loadContent(refresh: true, source: "perDeviceRecommendationsChanged")
                        }
                    }
                    .onChange(of: settingsStore.settings.dynamicIslandMode, initial: true) { _, _ in
                        playerRouter.playbackLiveActivity.settingDidChange()
                    }
                    .onOpenURL { url in handleOpenURL(url) }
                    .onChange(of: scenePhase, initial: true) { _, phase in
                        shareIntentCoordinator.setActive(phase == .active)
                        if phase == .active {
                            consumePendingVideoFromLaunchArgs()
                            consumeDeepLinkFromLaunchArgs()
                            consumeChannelDeepLinkFromLaunchArgs()
                            consumeQueueInjectFromLaunchArgs()
                            authService.handleForeground()
                            browseViewModel.refreshIfStale()
                        }
                    }
                    .onAppear {
                        enableShortsIfNeeded()
                        Task { await signOutIfNeeded() }
                    }
                    .alert(item: $shareIntentCoordinator.notice) { item in
                        if item.canRetry {
                            Alert(
                                title: Text(item.title),
                                message: Text(item.message),
                                primaryButton: .default(Text("Retry")) { shareIntentCoordinator.retry() },
                                secondaryButton: .cancel()
                            )
                        } else {
                            Alert(title: Text(item.title), message: Text(item.message), dismissButton: .default(Text("OK")))
                        }
                    }
    }

    // MARK: - URL handling

    @MainActor
    private func handleOpenURL(_ url: URL) {
        if shareIntentCoordinator.handleOpenURL(url) { return }
        let scheme = url.scheme?.lowercased() ?? ""

        // ipockettube:// is canonical; smarttube:// remains a hidden compatibility alias.
        guard ["ipockettube", "smarttube"].contains(scheme),
              url.host?.lowercased() == "video", url.user == nil, url.password == nil,
              url.port == nil, url.pathComponents.count == 2,
              ShareIntentInbox.isValidVideoID(url.lastPathComponent)
        else { return }
        let videoID = url.lastPathComponent
        // Use video ID as placeholder title during UI testing so player.titleLabel
        // has non-empty text and is visible to XCTest in the AX tree from the moment
        // the player opens, before the API call returns the real title.
        let isUITesting = ProcessInfo.processInfo.arguments.contains("--uitesting")
        browseViewModel.deepLinkedVideo = Video(id: videoID, title: isUITesting ? videoID : "", channelTitle: "")

    }

    /// Handles `--uitesting-deeplink-video=<id>` launch argument.
    ///
    /// Simulates `OpenYouTubeVideoIntent.perform()` firing `ipockettube://video/<id>`
    /// by re-opening the URL through `UIApplication.shared.open(_:)`. This goes through
    /// the registered `onOpenURL` handler, which fires after the view hierarchy is
    /// fully set up — avoiding the timing issue of setting `deepLinkedVideo` directly
    /// during the initial scene-phase `.active` callback.
    @MainActor
    private func consumeDeepLinkFromLaunchArgs() {
        guard !deepLinkLaunchArgConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-deeplink-video=") }) else { return }
        let videoID = String(arg.dropFirst("--uitesting-deeplink-video=".count))
        guard !videoID.isEmpty, let deepLink = URL(string: "ipockettube://video/\(videoID)") else { return }
        deepLinkLaunchArgConsumed = true
        Task { @MainActor in
            // If the user is signed in but the access token is still being refreshed
            // (expired on cold start), wait up to 5 s for the proactive refresh to
            // finish before opening the video URL. Without this wait, the source search
            // runs with hasAuthToken=false and falls back to muxed-only quality,
            // causing DASH quality-switch tests to fail even on an authenticated simulator.
            if authService.isSignedIn, authService.accessToken == nil {
                for _ in 0..<50 {
                    try? await Task.sleep(nanoseconds: 100_000_000)   // 100 ms
                    if authService.accessToken != nil { break }
                }
            }
            let isUITesting = ProcessInfo.processInfo.arguments.contains("--uitesting")
            if isUITesting {
                // On cold-start simulator launches, UIApplication.shared.open() can
                // race against the view hierarchy not yet being fully mounted, causing
                // the URL to be silently dropped.  Set deepLinkedVideo directly instead,
                // with a brief 0.5 s settling delay so landscapePlayerCover is registered.
                // Use the video ID as the placeholder title so player.titleLabel has
                // non-empty text immediately (empty Text is pruned from the AX tree).
                try? await Task.sleep(nanoseconds: 500_000_000)   // 0.5 s
                browseViewModel.deepLinkedVideo = Video(id: videoID, title: videoID, channelTitle: "")
            } else {
                await UIApplication.shared.open(deepLink)
            }
        }
    }

    /// Handles `--uitesting-inject-queue-video-ids=<id1,id2,...>` launch argument.
    ///
    /// Populates `CurrentQueueStore` with the given video IDs in order so UI tests
    /// can exercise queue auto-advance and prefetch behaviour without navigating
    /// through the full Library UI. The first video is also opened via deeplink
    /// so the player starts automatically. Fires only once per launch.
    @MainActor
    private func consumeQueueInjectFromLaunchArgs() {
        guard !queueInjectConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-inject-queue-video-ids=") }) else { return }
        let raw = String(arg.dropFirst("--uitesting-inject-queue-video-ids=".count))
        let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }
        queueInjectConsumed = true
        Task {
            // Use the video ID as a placeholder title so player.titleLabel is non-empty
            // from the moment each video starts loading. This allows UI tests to detect
            // video transitions via title changes (prevLabel != currentLabel) even before
            // the real title arrives from the /player API response.
            let videos = ids.map { Video(id: $0, title: $0, channelTitle: "") }
            await CurrentQueueStore.shared.replaceAll(with: videos)
            // Use videoAt(index: 0) so the Video carries the queue playlistId and
            // playlistIndex — required for the prefetch trigger in load(video:).
            if let firstQueued = await CurrentQueueStore.shared.videoAt(index: 0) {
                await MainActor.run {
                    browseViewModel.deepLinkedVideo = firstQueued
                }
            }
        }
    }

    /// Handles `--uitesting-pending-video=<id>` launch argument.
    ///
    /// A UI test hook for the player presentation only. The App Group
    /// inbox itself is covered separately by unit and system share tests.
    @MainActor
    private func consumePendingVideoFromLaunchArgs() {
        guard !pendingVideoArgConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-pending-video=") }) else { return }
        let videoID = String(arg.dropFirst("--uitesting-pending-video=".count))
        guard !videoID.isEmpty else { return }
        pendingVideoArgConsumed = true
        browseViewModel.deepLinkedVideo = Video(id: videoID, title: "", channelTitle: "")
    }

    /// Handles `--uitesting-deeplink-channel=<channelId>` launch argument.
    ///
    /// Posts `.openChannel` via NotificationCenter so the active navigation host
    /// (HomeView, BrowseView, or PlaylistView) pushes `ChannelView` directly,
    /// bypassing the need to navigate through the player or search results.
    /// Fires only once per launch so repeated `.active` transitions are no-ops.
    @MainActor
    private func consumeChannelDeepLinkFromLaunchArgs() {
        guard !channelDeepLinkConsumed else { return }
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-deeplink-channel=") }) else { return }
        let channelID = String(arg.dropFirst("--uitesting-deeplink-channel=".count))
        guard !channelID.isEmpty else { return }
        channelDeepLinkConsumed = true
        // Wrap in a Task to yield one run-loop tick so the HomeView's
        // onReceive(.openChannel) handler is registered before the notification fires.
        Task { @MainActor in
            NotificationCenter.default.post(
                name: Notification.Name("com.ipockettube.openChannel"),
                object: nil,
                userInfo: ["channelId": channelID, "channelTitle": ""]
            )
        }
    }
}
