import AVFoundation
import os
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Player Abstraction

/// Abstracts `AVPlayer.replaceCurrentItem(with:)` so `PlaybackQualityManager` can be
/// tested without real network or playback. `AVPlayer` satisfies this via the extension
/// below; tests supply a `MockPlayer`.
protocol PlayerItemSwappable: AnyObject {
    var rate: Float { get set }
    func replaceCurrentItem(with item: AVPlayerItem?)
}
extension AVPlayer: PlayerItemSwappable {}

// MARK: - QualityContext

/// Read-only (and narrowly write-accessible) context that `PlaybackQualityManager` pulls
/// from its coordinator (`PlaybackViewModel`). ISP-1: separates state reads from callbacks.
@MainActor
protocol QualityContext: AnyObject {
    /// Источник, который можно собрать заново; `nil` — менять качество не у чего.
    var reloadableSource: ResolvedStream? { get }
    var settings: AppSettings { get }
    var currentVideo: Video? { get }
    var currentTime: TimeInterval { get }
    var toastMessage: String? { get set }
    /// Data saver / audio-only decision for the current video.
    var streamsAudioOnlyNow: Bool { get }
    var latestExplicitSeek: (sequence: UInt, target: TimeInterval)? { get }
}

extension QualityContext {
    var latestExplicitSeek: (sequence: UInt, target: TimeInterval)? { nil }
}

// MARK: - QualityEventHandler

/// Callbacks fired by `PlaybackQualityManager` when a player-item state change requires
/// coordinator-level action (seek, audio-track load, error recovery).
/// ISP-1: separates lifecycle callbacks from the context reads above.
@MainActor
protocol QualityEventHandler: AnyObject {
    /// Captured when the proxy actually starts, not inferred from settings after an await.
    func noteConfiguredProxy(_ url: URL, audioOnly: Bool)
    /// Called when a quality-switch `AVPlayerItem` becomes `.readyToPlay`.
    /// The coordinator must seek to `seekTo` (if > 0), mark `isPlaying`, and load audio tracks.
    func qualityItemDidBecomeReady(_ item: AVPlayerItem, seekTo: TimeInterval)
    /// Called when a quality-switch `AVPlayerItem` enters `.failed` with the full error context.
    /// The coordinator uses `qualityRecoveryAction(for:quality:hasAppliedH264Cap:)` to
    /// dispatch the appropriate recovery path.
    func qualityItemDidFail(
        error: Error?,
        quality: AppSettings.VideoQuality,
        hasAppliedH264Cap: Bool  // snapshot: avoid race with qualityManager.hasAppliedH264Cap
    ) async
    /// Written by `reloadHLSItem` around `player.replaceCurrentItem` to suppress
    /// rate-observer false positives during the item swap.
    var isSwappingItem: Bool { get set }
    /// True from the moment `replaceCurrentItem` is called for a quality switch until
    /// `qualityItemDidBecomeReady` handles the new item. The periodic time observer
    /// suspends `currentTime` updates while this is true, preserving the last known
    /// position so that a user seek during the transition is not overwritten by a
    /// stale `player.currentTime()` from the not-yet-ready new item.
    var isQualityChangePending: Bool { get set }
}

/// Combined alias used by `PlaybackQualityManager.delegate`.
typealias QualityDelegate = QualityContext & QualityEventHandler

// MARK: - PlaybackQualityManager

/// Owns `selectedFormat`, `availableFormats`, `hlsVariantURLs`, `qualityTask`, and
/// `hasAppliedH264Cap`. Logic migrated from PlaybackViewModel+Quality.swift.
@MainActor
@Observable
final class PlaybackQualityManager {

    // MARK: - State

    var selectedFormat: VideoFormat? = nil
    /// The quality label most recently chosen by the user (e.g. "720p60").
    /// Unlike `selectedFormat`, this is NOT cleared when a CDN/composition failure
    /// reverts `selectedFormat` to nil. It reflects user *intent*, used by the
    /// Stats for Nerds "Selected" row and by UI tests that verify selectFormat was called.
    /// Cleared only when the user picks Auto or a new video loads.
    var pendingQualityLabel: String = ""
    var availableFormats: [VideoFormat] = []
    var hlsVariantURLs: [Int: URL] = [:]
    var hasAppliedH264Cap: Bool = false
    @ObservationIgnored var qualityTask: Task<Void, Never>? = nil
    @ObservationIgnored private var itemObserverTask: Task<Void, Never>? = nil
    @ObservationIgnored private var transitionGeneration: UInt = 0
    @ObservationIgnored private var startingExplicitSeek: UInt?
    // MARK: - Cross-load HLS manifest cache
    //
    // Delegated to HLSManifestCache.shared (iPocketTubeCore). Survives reset() so
    // revisited videos skip the manifest fetch. See HLSManifestCache for TTL / capacity.

    static func cachedHLSVariants(for videoId: String) -> [Int: URL]? {
        HLSManifestCache.shared.variants(for: videoId)
    }

    static func cacheHLSVariants(_ variants: [Int: URL], for videoId: String) {
        HLSManifestCache.shared.store(variants, for: videoId)
    }

    // MARK: - Dependencies

    @ObservationIgnored weak var delegate: (any QualityDelegate)?
    let player: any PlayerItemSwappable
    @ObservationIgnored let session: URLSession

    // MARK: - Init

    init(player: any PlayerItemSwappable, session: URLSession = .shared) {
        self.player = player
        self.session = session
    }

    // MARK: - Interface

    func reset() {
        selectedFormat = nil
        pendingQualityLabel = ""
        availableFormats = []
        hlsVariantURLs = [:]
        hasAppliedH264Cap = false
        cancel()
    }

    func cancel() {
        qualityTask?.cancel()
        qualityTask = nil
        hasAppliedH264Cap = false
        _ = beginTransition()
        delegate?.isQualityChangePending = false
    }

    private func beginTransition() -> UInt {
        transitionGeneration &+= 1
        startingExplicitSeek = delegate?.latestExplicitSeek?.sequence
        itemObserverTask?.cancel()
        itemObserverTask = nil
        return transitionGeneration
    }

    private func ownsTransition(_ generation: UInt) -> Bool {
        !Task.isCancelled && transitionGeneration == generation
    }

    /// One terminal handler for all quality sources, including timeout. Keeps
    /// the spinner/frozen timeline from surviving a discarded item.
    private func install(_ item: AVPlayerItem, at time: TimeInterval,
                         quality: AppSettings.VideoQuality, generation: UInt) {
        guard ownsTransition(generation) else { return }
        let previousProxyURL = ((player as? AVPlayer)?.currentItem?.asset as? AVURLAsset)?.url
        let nextURL = (item.asset as? AVURLAsset)?.url
        delegate?.isQualityChangePending = true
        delegate?.isSwappingItem = true
        player.replaceCurrentItem(with: item)
        delegate?.isSwappingItem = false
        if let previousProxyURL, previousProxyURL.host == "127.0.0.1", previousProxyURL != nextURL {
            Task { await HLSCachingProxy.shared.endSession(matching: previousProxyURL) }
        }

        itemObserverTask = Task { @MainActor [weak self, weak item] in
            guard let item else { return }
            let status = await PlaybackViewModel.waitForPlaybackItemStatus(item)
            guard let self, self.ownsTransition(generation) else { return }
            if let av = self.player as? AVPlayer, av.currentItem !== item { return }
            if status == .readyToPlay {
                // A user seek may already have completed on the old stream
                // while this replacement was being prepared. Zero is a valid target.
                let latest = self.delegate?.latestExplicitSeek
                let target = latest.flatMap { $0.sequence != self.startingExplicitSeek ? $0.target : nil } ?? time
                self.delegate?.qualityItemDidBecomeReady(item, seekTo: target)
            } else {
                self.delegate?.isQualityChangePending = false
                let error = item.error ?? NSError(
                    domain: "iPocketTube.Quality", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Выбранное качество не загрузилось."]
                )
                await self.delegate?.qualityItemDidFail(
                    error: error, quality: quality, hasAppliedH264Cap: self.hasAppliedH264Cap
                )
            }
        }
    }

    /// Switch to a specific quality. Pass `.auto` to return to Auto (no resolution cap).
    func selectFormat(_ format: VideoFormat?) {
        let previousLabel = selectedFormat.map { "\($0.height)p" } ?? "Auto"
        let newLabel = format.map { "\($0.height)p" } ?? "Auto"
        playerLog.notice("[quality] selectFormat: \(previousLabel) → \(newLabel)")
        selectedFormat = format
        pendingQualityLabel = format?.qualityLabel ?? ""
        delegate?.toastMessage = format.map { "\($0.height)p" } ?? "Auto"
        qualityTask?.cancel()
        _ = beginTransition()
        let request = transitionGeneration
        guard let delegate else {
            playerLog.error("[quality] selectFormat: delegate is nil — quality reload skipped")
            return
        }
        let savedTime = delegate.currentTime
        let quality: AppSettings.VideoQuality
        if let fmt = format {
            if let q = AppSettings.VideoQuality.from(height: fmt.height) {
                quality = q
            } else {
                playerLog.error("selectFormat: non-standard height \(fmt.height)p — no matching VideoQuality; falling back to .auto")
                assertionFailure("selectFormat received format with non-standard height \(fmt.height) not in VideoQuality enum")
                quality = .auto
            }
        } else {
            quality = .auto
        }
        qualityTask = Task { [weak self] in
            guard let self, self.ownsTransition(request) else { return }
            await self.reloadHLSItem(seekTo: savedTime, quality: quality)
        }
    }

    /// Собирает элемент заново из играющего источника.
    func reloadHLSItem(seekTo time: TimeInterval, quality: AppSettings.VideoQuality) async {
        guard let source = delegate?.reloadableSource else {
            playerLog.error("[quality] источник не умеет менять качество")
            return
        }
        guard !Task.isCancelled else { return }
        let transition = beginTransition()
        // Always use the master HLS URL so EXT-X-MEDIA alternate audio renditions are
        // preserved after a quality switch. YouTube variant playlists at 480p+ are
        // video-only and have no EXT-X-MEDIA groups → silent audio when used directly.
        // Quality preference is applied as ABR hints (preferredMaximumResolution +
        // preferredPeakBitRate), which strongly guide AVPlayer without replacing the item.
        // Keep the weak-network stream cache across quality switches.
        let audioOnly = delegate?.streamsAudioOnlyNow ?? false
        let local = await StreamCacheRouting.startSession(
            source, maxHeight: quality.maxHeight, audioOnly: audioOnly,
            externalPlayback: AirPlayRouting.isSelected(player as? AVPlayer)
        )
        // Файлы без прокси сыграть нельзя: пусть работает прежний элемент.
        guard var playURL = local ?? (source.kind == .files ? nil : source.url) else { return }
        guard ownsTransition(transition) else {
            if playURL.host == "127.0.0.1" {
                await HLSCachingProxy.shared.endSession(matching: playURL)
            }
            return
        }
        if playURL.host == "127.0.0.1", AirPlayRouting.isSelected(player as? AVPlayer) {
            await HLSCachingProxy.shared.endSession(matching: playURL)
            guard ownsTransition(transition), source.kind != .files else { return }
            playURL = source.url
        }
        delegate?.noteConfiguredProxy(playURL, audioOnly: audioOnly)
        let asset = AVURLAsset(url: playURL, options: ["AVURLAssetHTTPHeaderFieldsKey": source.headers])
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        // Reduce startup latency after a quality switch: play as soon as 2 s is buffered.
        item.preferredForwardBufferDuration = 2.0
        Task { [weak item] in
            try? await Task.sleep(for: .seconds(5))
            item?.preferredForwardBufferDuration = PlaybackBufferPolicy.videoForwardBuffer
        }
        if let cap = quality.maxHeight {
            let h = CGFloat(cap)
            let peakBR = peakBitRate(for: cap)
            item.preferredMaximumResolution = CGSize(width: h * 4, height: h)
            item.preferredPeakBitRate = peakBR
            playerLog.notice("Quality → \(cap)p via HLS master + ABR hints (maxRes=\(Int(h * 4))x\(cap) peakBR=\(Int(peakBR / 1_000_000))Mbps)")
        } else {
            // Auto: remove all constraints so AVPlayer's ABR runs unconstrained.
            item.preferredMaximumResolution = .zero
            item.preferredPeakBitRate = 0
            playerLog.notice("Quality → Auto via HLS master (ABR unconstrained: .zero / 0)")
        }
        install(item, at: time, quality: quality, generation: transition)
    }

    /// Sets `selectedFormat` to the best available format for the current quality preference,
    /// without returning a URL. Call this when the master HLS URL is already being used and
    /// only the `selectedFormat` state needs to reflect the preference (e.g. fallback paths
    /// that keep the master URL for EXT-X-MEDIA audio rendition reasons).
    func setSelectedFormatForCurrentPreference() {
        guard let settings = delegate?.settings,
              settings.preferredQuality != .auto,
              let maxH = settings.preferredQuality.maxHeight else {
            selectedFormat = nil
            return
        }
        selectedFormat = availableFormats.first { $0.height <= maxH }
    }

    /// Fetches the HLS master manifest and returns a map of stream height → variant playlist URL.
    func fetchHLSVariantURLs(url: URL) async -> [Int: URL] {
        var request = URLRequest(url: url)
        // Use the web browser (Chrome) UA to fetch HLS master manifests.
        // YouTube's manifest CDN (manifest.googlevideo.com) serves the full quality tier
        // (360p / 720p / 1080p) for browser UAs, but may return a mobile-optimised 360p-only
        // manifest when it detects an iOS YouTube app UA (com.google.ios.youtube/…).
        // This matches the UA that AVPlayer uses in loadAsync for HLS initial load
        // (InnerTubeClients.Web.userAgent) and avoids the iOS 26+ simulator dynamic-version
        // issue (Web.userAgent is a static Chrome string, never "iOS 26_5").
        request.setValue(
            InnerTubeClients.Web.userAgent,
            forHTTPHeaderField: "User-Agent"
        )
        // Embed browser context headers so the manifest CDN treats this as a legitimate
        // WEB_EMBEDDED_PLAYER / WebSafari / MWEB HLS manifest fetch.
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        request.timeoutInterval = 8
        guard let (data, _) = try? await self.session.data(for: request),
              let text = String(data: data, encoding: .utf8) else {
            playerLog.notice("HLS manifest fetch failed — showing all quality options")
            return [:]
        }
        let variants = parseHLSMasterManifest(text, baseURL: url.deletingLastPathComponent())
        playerLog.notice("HLS manifest parsed: heights=\(variants.keys.sorted().reversed())")
        return variants
    }

    /// Returns all playable video-only formats for the quality picker, sorted for display.
    ///
    /// Only `video/mp4` formats are included. WebM/VP9 is excluded because:
    /// - AVFoundation does not decode VP9/WebM on iOS.
    /// - YouTube's VP9 DASH streams (itag 278/598) return HTTP 403 from iOS, causing
    ///   quality switches to silently hang in `.unknown` status forever.
    ///
    /// Multiple formats at the same height (e.g. H.264 and AV1 at 1080p) are each shown
    /// as separate picker entries — the picker label includes the codec ("1080p H.264",
    /// "1080p AV1"). Selecting a specific entry uses that format's URL directly, so the
    /// user gets exactly the codec they tapped.
    static func deduplicatedVideoFormats(_ formats: [VideoFormat]) -> [VideoFormat] {
        let candidates = formats.filter {
            $0.url != nil && $0.height > 0 && $0.mimeType.hasPrefix("video/mp4")
        }
        // Sort: height desc → fps desc → H.264 (avc1) first → bitrate desc.
        return candidates.sorted(by: {
            if $0.height != $1.height { return $0.height > $1.height }
            if $0.fps != $1.fps { return $0.fps > $1.fps }
            let lhsH264 = $0.mimeType.contains("avc1")
            let rhsH264 = $1.mimeType.contains("avc1")
            if lhsH264 != rhsH264 { return lhsH264 }
            return ($0.bitrate ?? 0) > ($1.bitrate ?? 0)
        })
    }

    static let bitRateCaps: [Int: Double] = [
        2160: 45_000_000,
        1440: 20_000_000,
        1080: 15_000_000,
         720:  8_000_000,
         480:  4_000_000,
         360:  1_500_000,
    ]

    func peakBitRate(for height: Int) -> Double {
        if let exact = Self.bitRateCaps[height] { return exact }
        let sortedKeys = Self.bitRateCaps.keys.sorted()
        let lower = sortedKeys.last(where: { $0 <= height }) ?? sortedKeys.first ?? 480
        return Self.bitRateCaps[lower] ?? 4_000_000
    }

    func reloadHLSItemH264Capped(seekTo time: TimeInterval) async {
        guard let source = delegate?.reloadableSource, source.kind == .hls, !Task.isCancelled else { return }
        let transition = beginTransition()
        let asset = AVURLAsset(url: source.url, options: ["AVURLAssetHTTPHeaderFieldsKey": source.headers])
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        item.preferredMaximumResolution = CGSize(width: 1920, height: 1080)
        item.preferredPeakBitRate = peakBitRate(for: 1080)
        install(item, at: time, quality: .auto, generation: transition)
    }
}
