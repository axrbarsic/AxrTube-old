import SwiftUI
import iPocketTube
import iPocketTubeCore
import os

/// Unified entry point for iOS, iPadOS and macOS.
@main
struct AppEntry: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    @State private var commentsProbeStarted = false
    @State private var api: InnerTubeAPI
    @State private var authService: AuthService
    @State private var browseViewModel: BrowseViewModel
    @State private var settingsStore: SettingsStore
    #if os(iOS)
    @State private var playerStateStore: PlayerStateStore
    @State private var tosPlayerStateStore: TOSPlayerStateStore
    @State private var playerRouter: PlayerRouter
    #endif
    @State private var deepLinkLaunchArgConsumed = false
    @State private var pendingVideoArgConsumed = false
    @State private var channelDeepLinkConsumed = false
    @State private var queueInjectConsumed = false
    /// Shared download service for video cards. See iPocketTube/RootView.swift.
    @State private var cardDownloadService: VideoDownloadService
    @State private var audioDownloadService: AudioDownloadService
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @State private var shareIntentCoordinator: ShareIntentCoordinator
    #endif

    init() {
        #if os(iOS)
        PlaybackMetricsMonitor.start()
        #endif
        #if DEBUG && os(iOS)
        AudioRecoverySimulatorProbe.runIfRequested()
        #endif
        let settingsStore = SettingsStore()
        let poTokenProvider: (any PoTokenProvider)? = {
            if let url = settingsStore.settings.poTokenServiceURL {
                return ServerPoTokenProvider(serviceURL: url)
            }
            return BotGuardClient()
        }()
        let api = InnerTubeAPI(authToken: nil, poTokenProvider: poTokenProvider)
        _api             = State(initialValue: api)
        let authService = AuthService()
        _authService = State(initialValue: authService)
        _browseViewModel = State(initialValue: BrowseViewModel(api: api))
        _settingsStore   = State(initialValue: settingsStore)
        #if os(iOS)
        let playerStateStore = PlayerStateStore(api: api, settingsStore: settingsStore)
        let tosPlayerStateStore = TOSPlayerStateStore()
        _playerStateStore    = State(initialValue: playerStateStore)
        _tosPlayerStateStore = State(initialValue: tosPlayerStateStore)
        let playerRouter = PlayerRouter(
            playerState: playerStateStore,
            tosState: tosPlayerStateStore,
            settingsStore: settingsStore,
            api: api
        )
        _playerRouter = State(initialValue: playerRouter)
        _shareIntentCoordinator = State(initialValue: ShareIntentCoordinator(
            api: api,
            auth: authService,
            openVideo: { video in playerRouter.open(video: video, api: api) }
        ))
        #endif
        _cardDownloadService = State(initialValue: VideoDownloadService(api: api, settingsStore: settingsStore))
        _audioDownloadService = State(initialValue: AudioDownloadService(api: api))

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

    /// When launched with `--uitesting-shorts` the app skips the full navigation
    /// stack and presents ShortsPlayerView directly with three stub videos so
    /// XCUITest can exercise swipe-up / swipe-down navigation without a network
    /// call or sign-in state.
    private var isShortsUITesting: Bool {
        ProcessInfo.processInfo.arguments.contains("--uitesting-shorts")
    }

    #if DEBUG && os(iOS)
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
        #if os(macOS)
        WindowGroup {
            RootView()
                .environment(authService)
                .environment(browseViewModel)
                .environment(settingsStore)
                .environment(\.innerTubeAPI, api)
                .environment(cardDownloadService)
                .environment(audioDownloadService)
                .environment(DownloadStore.shared)
                .task(id: authService.authSnapshot) {
                    let snapshot = authService.authSnapshot
                    await api.applyAuthSnapshot(snapshot)
                    await browseViewModel.applyAuthSnapshot(snapshot)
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
                .onOpenURL { url in handleOpenURL(url) }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        consumeQueueInjectFromLaunchArgs()
                        consumeDeepLinkFromLaunchArgs()
                        authService.handleForeground()
                        browseViewModel.refreshIfStale()
                    }
                }
                .task {
                    enableShortsIfNeeded()
                    await signOutIfNeeded()
                }
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            SettingsView()
                .environment(authService)
                .environment(browseViewModel)
                .environment(settingsStore)
                .environment(DownloadStore.shared)
                .frame(minWidth: 480)
        }
        #elseif os(tvOS)
        // tvOS: no Share Extension, no Settings scene, no App Group pending video.
        // The device-code + QR sign-in flow works natively on Apple TV.
        WindowGroup {
            RootView()
                .environment(authService)
                .environment(browseViewModel)
                .environment(settingsStore)
                .environment(\.innerTubeAPI, api)
                .environment(cardDownloadService)
                .environment(audioDownloadService)
                .environment(DownloadStore.shared)
                .task(id: authService.authSnapshot) {
                    let snapshot = authService.authSnapshot
                    await api.applyAuthSnapshot(snapshot)
                    await browseViewModel.applyAuthSnapshot(snapshot)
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
        }
        #else
        WindowGroup {
            #if DEBUG && os(iOS)
            if let transcriptBookSmokeLanguage {
                TranscriptBookSmokeView(languageCode: transcriptBookSmokeLanguage)
                    .environment(playerRouter)
            } else if isDynamicIslandGalleryTesting {
                DynamicIslandModeGallery()
            } else if isShortsUITesting {
                ShortsPlayerView(videos: AppEntry.shortsForUITesting(), startIndex: 0, api: api)
                    .environment(authService)
                    .environment(settingsStore)
                    .environment(\.innerTubeAPI, api)
                    .environment(playerStateStore)
                    .environment(cardDownloadService)
                    .environment(audioDownloadService)
            } else {
                mainRootView
            }
            #else
            if isShortsUITesting {
                ShortsPlayerView(videos: AppEntry.shortsForUITesting(), startIndex: 0, api: api)
                    .environment(authService)
                    .environment(settingsStore)
                    .environment(\.innerTubeAPI, api)
                    .environment(playerStateStore)
                    .environment(cardDownloadService)
                    .environment(audioDownloadService)
            } else {
                mainRootView
            }
            #endif
        }
        #endif
    }

    #if os(iOS)
    private var mainRootView: some View {
        RootView()
                    .environment(authService)
                    .environment(browseViewModel)
                    .environment(settingsStore)
                    .environment(\.innerTubeAPI, api)
                    .environment(cardDownloadService)
                    .environment(audioDownloadService)
                    .environment(DownloadStore.shared)
                    #if os(iOS)
                    .environment(playerStateStore)
                    .environment(tosPlayerStateStore)
                    .environment(playerRouter)
                    #endif
                    .task(id: authService.authSnapshot) {
                        let snapshot = authService.authSnapshot
                        #if os(iOS)
                        playerStateStore.vm.applyAuthSnapshot(snapshot)
                        #endif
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
                            consumeBotGuardProbeFromLaunchArgs()
                            #if DEBUG
                            consumeCommentsProbeFromLaunchArgs()
                            #endif
                            authService.handleForeground()
                            browseViewModel.refreshIfStale()
                        }
                    }
                    .onAppear {
                        enableShortsIfNeeded()
                        Task { await signOutIfNeeded() }
                    }
                    #if os(iOS)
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
                    #endif
    }
    #endif

    // MARK: - URL handling

    @MainActor
    private func handleOpenURL(_ url: URL) {
        #if os(iOS)
        if shareIntentCoordinator.handleOpenURL(url) { return }
        #endif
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
        #if os(iOS)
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
        #endif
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

    /// Handles `--uitesting-botguard-probe=<videoId>` launch argument.
    ///
    /// Runs the full BotGuardClient pipeline (Phases 1-5) for the given videoId in a
    /// background task and logs the result. Intended for testing the WAA Create
    /// descramble fix (Option A) without wiring BotGuardClient into the production
    /// playback path.
    ///
    /// Log signatures to look for (AGENT-POST-RUN-CHECK):
    ///   Phase 1 ✅  "[BotGuard] challenge ok, globalName='...' jsLen=..."
    ///   Full ✅     "[BotGuardProbe] ✅ PIPELINE COMPLETE tokenLen=... videoId=..."
    ///   Full ❌     "[BotGuardProbe] ❌ PIPELINE FAILED error=... videoId=..."
    #if DEBUG
    /// `--uitesting-comments-probe=<videoId>`: read-only check of what the
    /// signed-in comment and notification endpoints return; writes
    /// Documents/comments_probe.json.
    private func consumeCommentsProbeFromLaunchArgs() {
        guard let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--uitesting-comments-probe=") }),
              !commentsProbeStarted else { return }
        commentsProbeStarted = true
        let videoID = String(arg.dropFirst("--uitesting-comments-probe=".count))
        let api = api
        Task {
            // Let the auth snapshot reach the API first.
            try? await Task.sleep(for: .seconds(4))
            let data = await api.commentsCapabilityProbe(videoId: videoID)
            guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("comments_probe.json") else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
    #endif

    @MainActor
    private func consumeBotGuardProbeFromLaunchArgs() {
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0.hasPrefix("--uitesting-botguard-probe=") }) else { return }
        let videoID = String(arg.dropFirst("--uitesting-botguard-probe=".count))
        guard !videoID.isEmpty else { return }
        // Use fully-qualified os.Logger to avoid type ambiguity with iPocketTube imports.
        let probeLog = os.Logger(subsystem: "com.void.ipockettube.app", category: "BotGuardProbe")
        probeLog.notice("[BotGuardProbe] 🔵 starting probe for videoId=\(videoID)")
        Task.detached {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            let resultURL = docs?.appendingPathComponent("bg_probe_result.txt")
            // Write "started" immediately so we know the task launched.
            try? "STARTED\nvideoId=\(videoID)\n".write(to: resultURL!, atomically: true, encoding: .utf8)
            let client = BotGuardClient()
            do {
                let token = try await client.token(for: videoID)
                let hasMinter = client.lastRunHasMinter
                let itLen = client.lastRunIntegrityTokenLen
                probeLog.notice("[BotGuardProbe] ✅ PIPELINE COMPLETE tokenLen=\(token.count) hasMinter=\(hasMinter) integrityTokenLen=\(itLen) videoId=\(videoID)")
                if let url = resultURL {
                    let result = "SUCCESS\ntokenLen=\(token.count)\nhasMinter=\(hasMinter)\nintegrityTokenLen=\(itLen)\nvideoId=\(videoID)\n"
                    try? result.write(to: url, atomically: true, encoding: .utf8)
                }
            } catch {
                probeLog.notice("[BotGuardProbe] ❌ PIPELINE FAILED error=\(String(describing: error)) videoId=\(videoID)")
                if let url = resultURL {
                    let result = "FAILED\nerror=\(error)\nvideoId=\(videoID)\n"
                    try? result.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    // MARK: - Stub data for UI testing

    /// Resolves the `[Video]` list used when launched with `--uitesting-shorts`.
    ///
    /// If the launch argument `--uitesting-shorts-ids=ID1,ID2,ID3` is present the
    /// returned videos use those real YouTube Short video IDs, allowing tests that
    /// verify actual playback (e.g. no error banner) to load real streams without
    /// navigating through the full app.
    ///
    /// If no custom IDs are provided the default `stubShorts` (fake IDs) are used,
    /// which is fine for tests that only exercise player UI (index label, swipes,
    /// controls overlay) and don't care about real video loading.
    static func shortsForUITesting() -> [Video] {
        let args = ProcessInfo.processInfo.arguments
        guard let idsArg = args.first(where: { $0.hasPrefix("--uitesting-shorts-ids=") }) else {
            return stubShorts
        }
        let raw = String(idsArg.dropFirst("--uitesting-shorts-ids=".count))
        let ids = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard !ids.isEmpty else { return stubShorts }
        return ids.enumerated().map { idx, id in
            Video(id: id, title: "Short \(idx + 1)", channelTitle: "Test Channel",
                  channelId: "UCBcRF18a7Qf58cCRy5xuWwQ", isShort: true)
        }
    }

    static let stubShorts: [Video] = [
        Video(id: "short-1", title: "Short One",   channelTitle: "Channel A", isShort: true),
        Video(id: "short-2", title: "Short Two",   channelTitle: "Channel B", isShort: true),
        Video(id: "short-3", title: "Short Three", channelTitle: "Channel C", isShort: true),
    ]
}
