import Foundation
import AVFoundation
import Observation
import os
import MediaPlayer
import iPocketTubeCore

extension PlaybackViewModel {
    public internal(set) var availableFormats: [VideoFormat] {
        get { qualityManager.availableFormats }
        set { qualityManager.availableFormats = newValue }
    }

    public internal(set) var selectedFormat: VideoFormat? {
        get { qualityManager.selectedFormat }
        set { qualityManager.selectedFormat = newValue }
    }

    /// The quality label last chosen by the user — persists even after CDN failure
    /// clears `selectedFormat`. Use this for UI labels that should show user intent.
    public var pendingQualityLabel: String {
        qualityManager.pendingQualityLabel
    }

    public internal(set) var sponsorSegments: [SponsorSegment] {
        get { sponsorBlockManager.sponsorSegments }
        set { sponsorBlockManager.sponsorSegments = newValue }
    }

    public internal(set) var currentToastSegment: SponsorSegment? {
        get { sponsorBlockManager.currentToastSegment }
        set { sponsorBlockManager.currentToastSegment = newValue }
    }

    public internal(set) var availableCaptions: [CaptionTrack] {
        get { captionsManager.availableCaptions }
        set { captionsManager.availableCaptions = newValue }
    }

    public internal(set) var selectedCaption: CaptionTrack? {
        get { captionsManager.selectedCaption }
        set { captionsManager.selectedCaption = newValue }
    }

    public internal(set) var currentCaptionCue: CaptionCue? {
        get { captionsManager.currentCaptionCue }
        set { captionsManager.currentCaptionCue = newValue }
    }

    public internal(set) var availableAudioTracks: [AudioTrack] {
        get { audioManager.availableAudioTracks }
        set { audioManager.availableAudioTracks = newValue }
    }

    public internal(set) var selectedAudioTrack: AudioTrack? {
        get { audioManager.selectedAudioTrack }
        set { audioManager.selectedAudioTrack = newValue }
    }

    public var likeStatus: LikeStatus { likeDislike.likeStatus }

    public func like() { likeDislike.like(videoId: currentVideo?.id) }

    public func dislike() { likeDislike.dislike(videoId: currentVideo?.id) }

    /// The chapter whose start time is closest-but-not-greater-than `currentTime`.
    /// Nil when no chapters are available or the video hasn't started.
    public var currentChapter: Chapter? {
        guard !chapters.isEmpty else { return nil }
        return chapters.last(where: { $0.startTime <= currentTime })
    }

    /// True when there is a chapter ahead of the current playhead position.
    public var hasNextChapter: Bool {
        chapters.contains { $0.startTime > currentTime }
    }

    /// True when the playhead can be moved backward to a chapter boundary —
    /// either to the start of the current chapter (if >3 s in) or to the previous one.
    public var hasPreviousChapter: Bool {
        guard let current = currentChapter else { return false }
        if currentTime - current.startTime > 3 { return true }
        return chapters.contains { $0.startTime < current.startTime }
    }

    /// True when at least one VIDEO end card is within its display window at the current playhead.
    /// Used by `PlayerView` to suppress swipe-overlay tap-to-toggle-controls so taps land on cards.
    public var hasVisibleEndCards: Bool {
        let ms = Int(currentTime * 1000)
        return endCards.contains { $0.style == .video && $0.videoId != nil && ms >= $0.startMs && ms <= $0.endMs }
    }

    /// Set after a Cannot-Decode failure on the Auto HLS master — forwarded to qualityManager.
    var hasAppliedH264Cap: Bool {
        get { qualityManager.hasAppliedH264Cap }
        set { qualityManager.hasAppliedH264Cap = newValue }
    }

    /// True while a SponsorBlock auto-skip seek is in-flight — forwarded to sponsorBlockManager.
    var isSkippingSegment: Bool { sponsorBlockManager.isSkippingSegment }

    var qualityTask: Task<Void, Never>? {
        get { qualityManager.qualityTask }
        set { qualityManager.qualityTask = newValue }
    }

    var hlsVariantURLs: [Int: URL] {
        get { qualityManager.hlsVariantURLs }
        set { qualityManager.hlsVariantURLs = newValue }
    }

    /// Remaining minutes on the sleep timer (nil = off). Observable so PlayerView can show it.
    public var sleepTimerMinutes: Int? { sleepTimer.sleepTimerMinutes }

    public func setSleepTimer(minutes: Int?) {
        sleepTimer.setSleepTimer(minutes: minutes) { [weak self] in
            self?.pausePlayback(reason: "sleep timer")
        }
    }

    /// Available sleep timer durations in minutes.
    public static let sleepTimerOptions: [Int] = [15, 30, 45, 60]

    // AVMediaSelectionGroup (forwarded to AudioTrackManager)
    @ObservationIgnored nonisolated var audioSelectionGroup: AVMediaSelectionGroup? {
        get { audioManager.audioSelectionGroup }
        set { audioManager.audioSelectionGroup = newValue }
    }

    @ObservationIgnored var audioOptionsByID: [String: AVMediaSelectionOption] {
        get { audioManager.audioOptionsByID }
        set { audioManager.audioOptionsByID = newValue }
    }

    // Caption cues (forwarded to CaptionsManager)
    var captionCues: [CaptionCue] {
        get { captionsManager.captionCues }
        set { captionsManager.captionCues = newValue }
    }

    @ObservationIgnored var captionFetchTask: Task<Void, Never>? {
        get { captionsManager.captionFetchTask }
        set { captionsManager.captionFetchTask = newValue }
    }
}
