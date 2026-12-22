import AVFoundation
#if canImport(UIKit)
import UIKit
#endif
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Установка найденного источника

/// Единственное место, где источник YouTube попадает в плеер: и при первом
/// запуске, и после отказа. Откуда он взялся, решает `SourceResolver`.
extension PlaybackViewModel {
    /// Показывает в интерфейсе то, что умеет источник: качества и описание.
    func adoptSource(_ source: ResolvedStream, session: PlaybackSession) {
        playingSource = source
        playerInfo = source.info
        selectedFormat = nil
        hlsVariantURLs = [:]
        let formats = Self.deduplicatedVideoFormats(source.info.formats)
        switch source.kind {
        case .hls:
            availableFormats = formats
            // Ответ плеера обещает больше качеств, чем есть в манифесте.
            session.run { [weak self] in
                let variants = try await session.wait { await self?.fetchHLSVariantURLs(url: source.url) ?? [:] }
                guard let self, self.playingSource?.key == source.key, !variants.isEmpty else { return }
                self.hlsVariantURLs = variants
                self.availableFormats = self.availableFormats.filter { variants.keys.contains($0.height) }
                if let selected = self.selectedFormat, variants[selected.height] == nil { self.selectedFormat = nil }
            }
        case .files:
            availableFormats = formats.filter { source.offeredHeights.contains($0.height) }
        case .muxed:
            availableFormats = formats.filter { $0.url == source.url }
        }
        playerLog.notice("[source] \(source.key) formats=\(availableFormats.count) url=\(PlaybackURLDiagnostics.safeSummary(source.url))")
    }

    /// `false`: источник некому отдать (файлам нужен прокси).
    func installSource(_ source: ResolvedStream, video: Video, session: PlaybackSession) async throws -> Bool {
        let maxHeight = settings.preferredQuality == .auto ? nil : settings.preferredQuality.maxHeight
        if let maxHeight { selectedFormat = availableFormats.first { $0.height <= maxHeight } }
        lastAttemptedStreamURL = source.url
        let audioOnly = wantsAudioOnly(video)
        guard let url = try await streamCachePlaybackURL(
            for: video, source: source, maxHeight: maxHeight, audioOnly: audioOnly, session: session
        ) else { return false }

        let item = AVPlayerItem(asset: AVURLAsset(
            url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": source.headers]
        ))
        item.audioTimePitchAlgorithm = .spectral
        // Быстрый старт: полсекунды данных и 360p, качество поднимается после готовности.
        item.preferredForwardBufferDuration = 0.5
        if source.kind != .muxed {
            item.preferredMaximumResolution = CGSize(width: 640, height: 360)
            item.preferredPeakBitRate = peakBitRate(for: 360)
        }
        noteConfiguredProxy(url, audioOnly: audioOnly)
        isQualityChangePending = false
        engine.install(item)
        duration = source.info.video.duration ?? 0
        // Приёмнику нельзя начинать с нуля, если есть сохранённое место.
        let startsWhenReady = usesAirPlayRoute && !video.isLive && (savedPositionToRestore ?? 0) > 2
        observeSourceReadiness(item, source: source, video: video, session: session, startsWhenReady: startsWhenReady)
        observeItemLifecycle(item)
        #if canImport(UIKit)
        setupRemoteCommandCenter()
        #endif
        if !startsWhenReady { requestPlaybackStart(expectedItem: item, reason: "network playback") }
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = true
        updateNowPlayingInfo()
        #endif
        // Безусловный вызов продлил бы показ кнопок, открытых касанием.
        if controlsVisible { scheduleControlsHide() }
        return true
    }

    private func observeSourceReadiness(_ item: AVPlayerItem, source: ResolvedStream, video: Video,
                                        session: PlaybackSession, startsWhenReady: Bool) {
        itemObserverTask?.cancel()
        itemObserverTask = session.run { [weak self] in
            let status = try await session.wait { await Self.waitForPlaybackItemStatus(item, timeout: .seconds(20)) }
            guard let self, self.player.currentItem === item else { return }
            guard status == .readyToPlay else {
                playerLog.error("[source] \(source.key) не открылся: \(String(describing: (item.error as NSError?)?.code))")
                // Сторож воспроизведения мог заметить отказ раньше.
                if self.sourceSearchTask == nil { self.startSourceSearch(video: video, error: item.error) }
                return
            }
            self.reportSourceReady(item, source: source)
            self.restoreWatchPositionIfNeeded()
            if startsWhenReady { self.requestPlaybackStart(expectedItem: item, reason: "receiver restore ready") }
            self.loadAudioTracks(from: item)
            self.engine.finishPreparing()
            self.applyAudioOnlyDecision()
            try await self.raiseQuality(of: item, source: source, session: session)
        }
    }

    private func reportSourceReady(_ item: AVPlayerItem, source: ResolvedStream) {
        let elapsed = Int(Date().timeIntervalSince(videoLoadStartedAt) * 1000)
        lastSuccessfulStreamType = source.key.description
        if timeToPlayMs == 0 {
            timeToPlayMs = elapsed
            playerLog.notice("[benchmark] readyToPlay in \(elapsed) ms since load() — \(source.key)")
            if elapsed > 4_000 {
                CrashlyticsLogger.recordSlowVideoLoad(
                    videoId: currentVideo?.id ?? "unknown", elapsedMs: elapsed, streamType: lastSuccessfulStreamType,
                    hasError: item.error != nil, errorDescription: item.error?.localizedDescription
                )
            }
        }
        if StreamMethodProbeSupport.forcedStreamMethod != nil {
            probeStreamResult = "\(source.kind) \(availableFormats.map(\.height).max() ?? 0)p"
        }
    }

    /// Подсказка меняется на том же элементе, поэтому картинка не прерывается.
    private func raiseQuality(of item: AVPlayerItem, source: ResolvedStream, session: PlaybackSession) async throws {
        try await session.sleep(.milliseconds(800))
        guard player.currentItem === item else { return }
        if timeToHighQualityMs == 0 { timeToHighQualityMs = Int(Date().timeIntervalSince(videoLoadStartedAt) * 1000) }
        // Большой запас вперёд: слабая сеть играет из буфера.
        item.preferredForwardBufferDuration = PlaybackBufferPolicy.videoForwardBuffer
        guard source.kind != .muxed else { return }
        if let height = settings.preferredQuality.maxHeight {
            item.preferredMaximumResolution = CGSize(width: CGFloat(height) * 4, height: CGFloat(height))
            item.preferredPeakBitRate = peakBitRate(for: height)
        } else {
            item.preferredMaximumResolution = .zero
            item.preferredPeakBitRate = 0
        }
    }
}
