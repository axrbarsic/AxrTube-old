import Foundation

extension CaptionsManager {
    public func rebuildTranscriptBook() {
        guard let identity = activePlaybackIdentity else { return }
        let usesRussianTranslation = transcriptSource == .appleTranslation
            && !captionCues.isEmpty
        let bookCues = usesRussianTranslation ? captionCues : sourceCues
        guard !bookCues.isEmpty else { return }
        startTranscriptBookBuild(
            cues: bookCues,
            languageCode: usesRussianTranslation ? "ru" : sourceTrackLanguageCode,
            playbackIdentity: identity,
            expectedSelectionGeneration: selectionGeneration,
            forceRebuild: true
        )
    }

    func startTranscriptBookBuild(
        cues: [CaptionCue],
        languageCode: String,
        playbackIdentity: CaptionPlaybackIdentity?,
        expectedSelectionGeneration: UInt64,
        forceRebuild: Bool
    ) {
        transcriptBookGeneration &+= 1
        transcriptBookTask?.cancel()
        transcriptBookTask = nil
        transcriptBookResult = nil
        transcriptBookState = .collecting
        guard let identity = playbackIdentity,
              activePlaybackIdentity == identity,
              let metadata = transcriptBookMetadata,
              let trackID = loadedTrackID ?? selectedCaption?.id,
              let transcriptBookLoader else {
            transcriptBookState = .failed
            return
        }
        let expectedBookGeneration = transcriptBookGeneration
        let request = TranscriptBookRequest(
            metadata: metadata,
            captionTrackID: trackID,
            languageCode: languageCode,
            cues: cues,
            forceRebuild: forceRebuild
        )
        transcriptBookTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await transcriptBookLoader(request)
                guard !Task.isCancelled,
                      self.activePlaybackIdentity == identity,
                      self.selectionGeneration == expectedSelectionGeneration,
                      self.transcriptBookGeneration == expectedBookGeneration else { return }
                self.transcriptBookResult = result
                self.transcriptBookState = .ready
                self.transcriptBookTask = nil
            } catch is CancellationError {
                guard self.activePlaybackIdentity == identity,
                      self.transcriptBookGeneration == expectedBookGeneration else { return }
                self.transcriptBookTask = nil
            } catch let failure as TranscriptBookFailure {
                guard self.activePlaybackIdentity == identity,
                      self.selectionGeneration == expectedSelectionGeneration,
                      self.transcriptBookGeneration == expectedBookGeneration else { return }
                self.transcriptBookResult = nil
                self.transcriptBookState = failure == .noCaptions ? .unavailable : .failed
                self.transcriptBookTask = nil
            } catch {
                guard self.activePlaybackIdentity == identity,
                      self.selectionGeneration == expectedSelectionGeneration,
                      self.transcriptBookGeneration == expectedBookGeneration else { return }
                self.transcriptBookResult = nil
                self.transcriptBookState = .failed
                self.transcriptBookTask = nil
            }
        }
    }

    func startRussianTranslation(
        currentTime: TimeInterval,
        playbackIdentity: CaptionPlaybackIdentity?,
        expectedSelectionGeneration: UInt64
    ) {
        russianTranslationGeneration &+= 1
        russianTranslationTask?.cancel()
        russianTranslationTask = nil
        captionCues = []
        currentCaptionCue = nil
        transcriptBookResult = nil
        transcriptBookState = .collecting
        lastTranslationPriorityTime = currentTime

        guard let identity = playbackIdentity,
              activePlaybackIdentity == identity,
              let russianTranscriptLoader else {
            transcriptState = .translationUnsupported
            transcriptBookState = .failed
            return
        }

        transcriptSource = .appleTranslation
        transcriptState = .translationPreparing
        let expectedTranslationGeneration = russianTranslationGeneration
        let request = RussianTranscriptRequest(
            videoID: identity.itemID,
            sourceTrackID: loadedTrackID ?? selectedCaption?.id ?? "unknown-track",
            sourceCues: sourceCues,
            sourceLanguageCode: "en",
            sourceHash: RussianTranscriptPolicy.sourceHash(cues: sourceCues),
            playbackTime: currentTime
        )
        russianTranslationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await russianTranscriptLoader(request) { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self,
                              !Task.isCancelled,
                              self.activePlaybackIdentity == identity,
                              self.selectionGeneration == expectedSelectionGeneration,
                              self.russianTranslationGeneration == expectedTranslationGeneration else { return }
                        self.applyRussianTranslationUpdate(update, currentTime: self.lastTranslationPriorityTime)
                    }
                }
                guard !Task.isCancelled,
                      self.activePlaybackIdentity == identity,
                      self.selectionGeneration == expectedSelectionGeneration,
                      self.russianTranslationGeneration == expectedTranslationGeneration else { return }
                // A progress callback may already be queued on MainActor. Invalidate
                // it before publishing the terminal result so a late partial batch
                // can never replace the completed Russian transcript.
                self.russianTranslationGeneration &+= 1
                guard RussianTranscriptPolicy.languageEvidence(in: result.cues) != .english else {
                    self.captionCues = []
                    self.currentCaptionCue = nil
                    self.transcriptState = .failed
                    self.russianTranslationTask = nil
                    return
                }
                self.captionCues = result.cues
                self.transcriptSource = .appleTranslation
                self.transcriptState = result.cues.isEmpty ? .unavailable : .ready
                self.updateCaptionCue(for: self.lastTranslationPriorityTime)
                self.russianTranslationTask = nil
                if result.cues.isEmpty {
                    self.transcriptBookState = .unavailable
                } else {
                    self.startTranscriptBookBuild(
                        cues: result.cues,
                        languageCode: "ru",
                        playbackIdentity: identity,
                        expectedSelectionGeneration: expectedSelectionGeneration,
                        forceRebuild: false
                    )
                }
            } catch is CancellationError {
                guard self.activePlaybackIdentity == identity,
                      self.russianTranslationGeneration == expectedTranslationGeneration else { return }
                self.russianTranslationGeneration &+= 1
                self.russianTranslationTask = nil
            } catch let failure as RussianTranscriptFailure {
                guard self.activePlaybackIdentity == identity,
                      self.russianTranslationGeneration == expectedTranslationGeneration else { return }
                self.russianTranslationGeneration &+= 1
                self.captionCues = []
                self.currentCaptionCue = nil
                self.transcriptState = switch failure {
                case .preparationDeclinedOrOffline: .translationRetryable
                case .unsupportedLanguagePair: .translationUnsupported
                case .translationFailed: .failed
                }
                self.transcriptBookState = .failed
                self.russianTranslationTask = nil
            } catch {
                guard self.activePlaybackIdentity == identity,
                      self.russianTranslationGeneration == expectedTranslationGeneration else { return }
                self.russianTranslationGeneration &+= 1
                self.captionCues = []
                self.currentCaptionCue = nil
                self.transcriptState = .failed
                self.transcriptBookState = .failed
                self.russianTranslationTask = nil
            }
        }
    }

    private func applyRussianTranslationUpdate(
        _ update: RussianTranscriptTranslationUpdate,
        currentTime: TimeInterval
    ) {
        switch update {
        case .stage(let stage):
            transcriptState = transcriptState(for: stage)
        case .translated(let cues, let stage):
            guard RussianTranscriptPolicy.languageEvidence(in: cues) != .english else { return }
            captionCues = CaptionTranscriptPolicy.normalizedCues(cues)
            transcriptSource = .appleTranslation
            transcriptState = transcriptState(for: stage)
            updateCaptionCue(for: currentTime)
        case .telemetry(let telemetry):
            russianTranscriptTelemetry = telemetry
        }
    }

    public func retryRussianTranslation() {
        guard !sourceCues.isEmpty,
              let identity = activePlaybackIdentity else { return }
        startRussianTranslation(
            currentTime: lastTranslationPriorityTime,
            playbackIdentity: identity,
            expectedSelectionGeneration: selectionGeneration
        )
    }

    var isTranslationActive: Bool {
        switch transcriptState {
        case .translationPreparing, .translationCurrentFragment, .translationAhead,
             .translationRemaining:
            true
        default:
            false
        }
    }
}
