import Foundation

// MARK: - CaptionsManager

/// Owns caption state: `availableCaptions`, `selectedCaption`, `currentCaptionCue`,
/// `captionCues`, and `captionFetchTask`. Fully self-contained — no delegate needed.
@MainActor
@Observable
public final class CaptionsManager {

    public typealias CueLoader = @Sendable (URL) async throws -> [CaptionCue]
    public typealias RussianTranscriptLoader = @MainActor @Sendable (
        RussianTranscriptRequest,
        @escaping @Sendable (RussianTranscriptTranslationUpdate) -> Void
    ) async throws -> RussianTranscriptResult
    public typealias RussianTranscriptPriorityUpdater = @MainActor @Sendable (TimeInterval) -> Void
    public typealias TranscriptBookLoader = @MainActor @Sendable (
        TranscriptBookRequest
    ) async throws -> TranscriptBookResult

    // MARK: - State

    public var availableCaptions: [CaptionTrack] = []
    public var selectedCaption: CaptionTrack? = nil
    public var currentCaptionCue: CaptionCue? = nil
    public internal(set) var transcriptState: CaptionTranscriptState = .loading
    public internal(set) var transcriptSource: TranscriptSource?
    public internal(set) var russianTranscriptTelemetry: RussianTranscriptTelemetry?
    public var captionCues: [CaptionCue] = []
    public internal(set) var transcriptBookState: TranscriptBookState = .collecting
    public internal(set) var transcriptBookResult: TranscriptBookResult?

    // Not observed (task handle, not UI state)
    @ObservationIgnored public var captionFetchTask: Task<Void, Never>? = nil
    @ObservationIgnored public internal(set) var russianTranslationTask: Task<Void, Never>? = nil
    @ObservationIgnored public internal(set) var transcriptBookTask: Task<Void, Never>? = nil

    public private(set) var activePlaybackIdentity: CaptionPlaybackIdentity?

    private let cueLoader: CueLoader
    let russianTranscriptLoader: RussianTranscriptLoader?
    private let russianTranscriptPriorityUpdater: RussianTranscriptPriorityUpdater?
    let transcriptBookLoader: TranscriptBookLoader?
    private var playbackGeneration: UInt64 = 0
    var selectionGeneration: UInt64 = 0
    var russianTranslationGeneration: UInt64 = 0
    var transcriptBookGeneration: UInt64 = 0
    var loadedTrackID: String?
    var sourceTrackLanguageCode = ""
    var sourceCues: [CaptionCue] = []
    var lastTranslationPriorityTime: TimeInterval = 0
    var transcriptBookMetadata: TranscriptBookMetadata?

    // MARK: - Init

    public init(
        cueLoader: @escaping CueLoader = { url in
            try await WebVTTParser().fetchCues(from: url)
        },
        russianTranscriptLoader: RussianTranscriptLoader? = nil,
        russianTranscriptPriorityUpdater: RussianTranscriptPriorityUpdater? = nil,
        transcriptBookLoader: TranscriptBookLoader? = nil
    ) {
        self.cueLoader = cueLoader
        self.russianTranscriptLoader = russianTranscriptLoader
        self.russianTranscriptPriorityUpdater = russianTranscriptPriorityUpdater
        self.transcriptBookLoader = transcriptBookLoader
    }

    // MARK: - Interface

    public func reset() {
        playbackGeneration &+= 1
        selectionGeneration &+= 1
        activePlaybackIdentity = nil
        clearCaptionState()
    }

    @discardableResult
    public func beginPlaybackItem(
        _ itemID: String,
        bookMetadata: TranscriptBookMetadata? = nil
    ) -> CaptionPlaybackIdentity {
        playbackGeneration &+= 1
        selectionGeneration &+= 1
        let identity = CaptionPlaybackIdentity(
            itemID: itemID,
            generation: playbackGeneration
        )
        activePlaybackIdentity = identity
        clearCaptionState()
        transcriptBookMetadata = bookMetadata ?? TranscriptBookMetadata(
            videoID: itemID,
            title: "Стенограмма",
            channelTitle: ""
        )
        transcriptState = .loading
        transcriptBookState = .collecting
        return identity
    }

    /// Restores a complete document without starting media playback or network work.
    @discardableResult
    public func restoreTranscript(_ result: TranscriptBookResult, for identity: CaptionPlaybackIdentity) -> Bool {
        guard activePlaybackIdentity == identity,
              result.document.metadata.videoID == identity.itemID else { return false }
        transcriptBookResult = result
        transcriptState = .ready
        transcriptBookState = .ready
        return true
    }

    @discardableResult
    public func applyAvailableCaptions(
        _ tracks: [CaptionTrack],
        for identity: CaptionPlaybackIdentity,
        preferredLanguage: String?,
        currentTime: TimeInterval = 0
    ) -> Bool {
        guard activePlaybackIdentity == identity else { return false }
        availableCaptions = tracks
        guard !tracks.isEmpty else {
            selectedCaption = nil
            transcriptSource = nil
            transcriptState = .unavailable
            transcriptBookState = .unavailable
            return true
        }
        transcriptSource = .youtubeCaptions
        guard let transcriptTrack = TranscriptBookPolicy.preferredTrack(in: tracks) else {
            transcriptState = .unavailable
            transcriptBookState = .unavailable
            return true
        }
        // Prefer a real Russian YouTube track. English is kept as a private
        // source and translated by the single Apple Translation owner before
        // any cue or book artifact becomes visible to the user.
        selectedCaption = transcriptTrack
        sourceTrackLanguageCode = transcriptTrack.languageCode
        loadCuesIfNeeded(for: transcriptTrack, currentTime: currentTime)
        return true
    }

    @discardableResult
    public func failCaptionMetadata(for identity: CaptionPlaybackIdentity) -> Bool {
        guard activePlaybackIdentity == identity else { return false }
        russianTranslationGeneration &+= 1
        russianTranslationTask?.cancel()
        russianTranslationTask = nil
        availableCaptions = []
        selectedCaption = nil
        currentCaptionCue = nil
        captionCues = []
        transcriptSource = .youtubeCaptions
        transcriptState = .failed
        transcriptBookState = .failed
        transcriptBookResult = nil
        sourceCues = []
        return true
    }

    nonisolated public static func preferredTrack(
        in tracks: [CaptionTrack],
        languageCode: String?
    ) -> CaptionTrack? {
        guard let languageCode, !languageCode.isEmpty, !tracks.isEmpty else { return nil }
        let base = languageCode.components(separatedBy: "-").first ?? languageCode
        return tracks.first(where: { $0.languageCode == languageCode })
            ?? tracks.first(where: { $0.languageCode.hasPrefix(base) })
    }

    private func clearCaptionState() {
        russianTranslationGeneration &+= 1
        transcriptBookGeneration &+= 1
        availableCaptions = []
        selectedCaption = nil
        currentCaptionCue = nil
        captionCues = []
        transcriptSource = nil
        russianTranscriptTelemetry = nil
        transcriptBookResult = nil
        transcriptBookState = .collecting
        transcriptState = .loading
        loadedTrackID = nil
        sourceTrackLanguageCode = ""
        sourceCues = []
        transcriptBookMetadata = nil
        lastTranslationPriorityTime = 0
        captionFetchTask?.cancel()
        captionFetchTask = nil
        russianTranslationTask?.cancel()
        russianTranslationTask = nil
        transcriptBookTask?.cancel()
        transcriptBookTask = nil
    }

    public func cancel() {
        selectionGeneration &+= 1
        russianTranslationGeneration &+= 1
        transcriptBookGeneration &+= 1
        captionFetchTask?.cancel()
        captionFetchTask = nil
        russianTranslationTask?.cancel()
        russianTranslationTask = nil
        transcriptBookTask?.cancel()
        transcriptBookTask = nil
    }

    /// Selects the caption overlay track. Pass `nil` to hide the overlay while
    /// retaining the already loaded transcript owned by this manager.
    public func selectCaption(_ track: CaptionTrack?, currentTime: TimeInterval = 0) {
        selectedCaption = track
        guard let track else { return }
        sourceTrackLanguageCode = track.languageCode
        loadCuesIfNeeded(for: track, currentTime: currentTime)
    }

    private func loadCuesIfNeeded(for track: CaptionTrack, currentTime: TimeInterval) {
        if loadedTrackID == track.id {
            updateCaptionCue(for: currentTime)
            return
        }

        selectionGeneration &+= 1
        let expectedSelectionGeneration = selectionGeneration
        let expectedPlaybackIdentity = activePlaybackIdentity
        loadedTrackID = track.id
        currentCaptionCue = nil
        captionCues = []
        sourceCues = []
        transcriptState = .loading
        russianTranslationGeneration &+= 1
        russianTranslationTask?.cancel()
        russianTranslationTask = nil
        captionFetchTask?.cancel()
        captionFetchTask = nil
        let timeToApply = currentTime
        captionFetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let cues = CaptionTranscriptPolicy.normalizedCues(
                    try await self.cueLoader(track.baseURL)
                )
                guard !Task.isCancelled,
                      self.selectionGeneration == expectedSelectionGeneration,
                      self.activePlaybackIdentity == expectedPlaybackIdentity,
                      self.loadedTrackID == track.id else { return }
                self.applyLoadedSourceCues(
                    cues,
                    trackLanguageCode: track.languageCode,
                    currentTime: timeToApply,
                    playbackIdentity: expectedPlaybackIdentity,
                    selectionGeneration: expectedSelectionGeneration
                )
            } catch {
                guard !Task.isCancelled,
                      self.selectionGeneration == expectedSelectionGeneration,
                      self.activePlaybackIdentity == expectedPlaybackIdentity,
                      self.loadedTrackID == track.id else { return }
                self.captionCues = []
                self.sourceCues = []
                self.currentCaptionCue = nil
                self.transcriptState = .failed
                self.transcriptBookResult = nil
                self.transcriptBookState = .failed
            }
        }
    }

    private func applyLoadedSourceCues(
        _ cues: [CaptionCue],
        trackLanguageCode: String,
        currentTime: TimeInterval,
        playbackIdentity: CaptionPlaybackIdentity?,
        selectionGeneration: UInt64
    ) {
        guard !cues.isEmpty else {
            sourceCues = []
            captionCues = []
            transcriptState = .unavailable
            transcriptBookResult = nil
            transcriptBookState = .unavailable
            return
        }
        sourceCues = cues
        sourceTrackLanguageCode = trackLanguageCode
        let language = TranscriptBookPolicy.baseLanguage(trackLanguageCode)
        guard language == "ru" || language == "en" else {
            captionCues = []
            currentCaptionCue = nil
            transcriptState = .unavailable
            transcriptBookResult = nil
            transcriptBookState = .unavailable
            return
        }
        switch RussianTranscriptPolicy.resolvedSourceLanguage(
            cues: cues,
            trackLanguageCode: trackLanguageCode
        ) {
        case .russian:
            russianTranslationGeneration &+= 1
            russianTranslationTask?.cancel()
            russianTranslationTask = nil
            captionCues = cues
            transcriptSource = .youtubeCaptions
            transcriptState = .ready
            updateCaptionCue(for: currentTime)
            startTranscriptBookBuild(
                cues: cues,
                languageCode: "ru",
                playbackIdentity: playbackIdentity,
                expectedSelectionGeneration: selectionGeneration,
                forceRebuild: false
            )
        case .english:
            captionCues = []
            currentCaptionCue = nil
            transcriptBookResult = nil
            transcriptBookState = .collecting
            startRussianTranslation(
                currentTime: currentTime,
                playbackIdentity: playbackIdentity,
                expectedSelectionGeneration: selectionGeneration
            )
        case .ambiguous:
            captionCues = []
            currentCaptionCue = nil
            transcriptState = .unavailable
            transcriptBookResult = nil
            transcriptBookState = .unavailable
        }
    }

    func transcriptState(
        for stage: RussianTranscriptTranslationStage
    ) -> CaptionTranscriptState {
        switch stage {
        case .preparingAssets: .translationPreparing
        case .translatingCurrentFragment: .translationCurrentFragment
        case .translatingAhead: .translationAhead
        case .translatingRemaining: .translationRemaining
        }
    }

    /// Updates `currentCaptionCue` for the given playback position.
    public func updateCaptionCue(for time: TimeInterval) {
        if isTranslationActive,
           time.isFinite,
           abs(time - lastTranslationPriorityTime) >= 0.75 {
            lastTranslationPriorityTime = max(0, time)
            russianTranscriptPriorityUpdater?(lastTranslationPriorityTime)
        }
        guard let index = CaptionTranscriptPolicy.activeCueIndex(in: captionCues, at: time) else {
            currentCaptionCue = nil
            return
        }
        currentCaptionCue = captionCues[index]
    }
}
