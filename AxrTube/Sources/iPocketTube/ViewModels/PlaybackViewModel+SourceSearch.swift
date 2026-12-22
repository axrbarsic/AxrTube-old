import AVFoundation
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Замена отказавшего источника

extension PlaybackViewModel {
    /// Что спросить у `SourceResolver` прямо сейчас.
    func sourceRequest(for video: Video) -> SourceResolver.Request {
        var request = SourceResolver.Request(video: video.id)
        request.isSignedIn = hasAuthToken
        request.remotePlayback = usesAirPlayRoute
        request.excluded = sourceAttempts.excluded(strict: usesAirPlayRoute)
        request.only = StreamMethodProbeSupport.forcedClient
        return request
    }

    /// Запоминает отказ играющего источника и ищет другой с того же места.
    /// `sourceFailed: false` — источник исправен, но не подходит для нового маршрута.
    func startSourceSearch(video: Video, error: Error?, sourceFailed: Bool = true) {
        if settings.combatMode { scheduleCombatRecovery(); return }
        if sourceFailed { noteSourceFailure() }
        sourceSearchTask?.cancel()
        let generation = playbackGeneration
        let id = UUID()
        sourceSearchID = id
        sourceSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sourceSearchID == id {
                    self.sourceSearchID = nil
                    self.sourceSearchTask = nil
                }
            }
            guard self.ownsPlayback(generation, videoID: video.id) else { return }
            await self.searchSource(video: video, error: error, generation: generation)
        }
    }

    /// Отказ засчитывается источнику один раз, сколько бы сторожей его ни заметили.
    private func noteSourceFailure() {
        guard let source = playingSource else { return }
        playingSource = nil
        let watched = player.currentItem?.accessLog()?.events.reduce(0) { $0 + max(0, $1.durationWatched) } ?? 0
        sourceAttempts.failed(source.key, playedFor: watched)
        playerLog.notice("[source] отказал \(source.key), сыграно \(Int(watched)) с")
    }

    private func searchSource(video: Video, error original: Error?, generation: UInt) async {
        let position = pendingSeekTarget ?? savedPositionToRestore
            ?? (usesAirPlayRoute ? airPlayHandoffPosition() : nil) ?? currentTime
        if position > 0 { savedPositionToRestore = position }
        isLoading = true
        cancelPlaybackProgressWatch()
        await VideoPreloadCache.shared.invalidatePlayerInfo(for: video.id)
        HLSManifestCache.shared.invalidate(for: video.id)
        do {
            while sourceAttempts.canSearch {
                sourceAttempts.beginSearch()
                let source = try await sourceResolver.resolve(sourceRequest(for: video))
                guard ownsPlayback(generation, videoID: video.id) else { return }
                let isFirstAnswer = playerInfo == nil
                adoptSource(source, video: video, generation: generation)
                if isFirstAnswer { autoApplyCaptionPreference(tracks: source.info.captionTracks) }
                if await installSource(source, video: video, generation: generation) { return }
                guard ownsPlayback(generation, videoID: video.id) else { return }
                noteSourceFailure()
            }
            failSourceSearch(original ?? PlaybackTransportError.failedWhilePlaying)
        } catch {
            guard ownsPlayback(generation, videoID: video.id), !(error is CancellationError) else { return }
            playerLog.error("[source] поиск не удался: \(String(describing: error))")
            if await playSavedStreamIfAvailable(video, generation: generation) { return }
            guard ownsPlayback(generation, videoID: video.id) else { return }
            failSourceSearch(error)
        }
    }

    /// Крутилка не должна пережить поиск: иначе она закрывает сообщение об ошибке.
    private func failSourceSearch(_ problem: Error) {
        player.pause()
        isPlaying = false
        isLoading = false
        error = problem
        #if canImport(UIKit)
        updateNowPlayingPlayback()
        #endif
    }
}
