import Foundation
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Что сопровождает смену состояния

extension PlaybackViewModel {
    func playbackStateChanged(from old: PlaybackState, to new: PlaybackState) {
        if !new.isPreparing { retryStatusMessage = nil }
        if new.isPlaying, !old.isPlaying {
            // Межпроцессный сигнал: UI-тесты измеряют по нему время запуска.
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName("com.void.ipockettube.player.ready" as CFString),
                nil, nil, true
            )
            checkWrongVideoOnFirstPlay()
        }
        if let error = new.error { reportPlaybackError(error) }
    }

    private func reportPlaybackError(_ error: Error) {
        let nsError = error as NSError
        // Transient connectivity errors are expected in poor-network conditions and are
        // not actionable via Crashlytics. Logging them caused a spike in non-fatal events
        // in v2.0 — skip them.
        //   -1    = unknown (generic network failure, same signal as below)
        //   -999  = request cancelled (AVPlayer or URLSession cancelled in-flight
        //           request — user navigated away or a superseded task was cancelled)
        //   -1001 = request timed out (slow server or poor connectivity)
        //   -1005 = network connection lost
        //   -1009 = device offline
        //   -1202 = invalid/untrusted certificate (SSL inspection proxy, user-side issue)
        let transientCodes = [-1, -999, -1001, -1005, -1009, -1202]
        guard !(nsError.domain == NSURLErrorDomain && transientCodes.contains(nsError.code)) else {
            return
        }
        // APIError.unavailable means YouTube's server returned a known-unplayable status
        // (bot-detection, rate-limit, private/members-only, region block, cipher-protected
        // URLs). These are never app bugs — log at notice level but don't inflate the
        // Crashlytics non-fatal list. Pattern-match directly on the type rather than
        // relying on NSError.code (which shifts when enum cases are reordered).
        // APIError.ipBlocked is handled with a dedicated non-fatal in the loading path
        // (vpn_ip_block=true) — skip double-logging here.
        if let apiError = error as? APIError {
            if case .unavailable = apiError { return }
            if case .ipBlocked = apiError { return }
        }
        playerLog.recordNonFatal(error, userInfo: [
            "video_id":          currentVideo?.id    ?? "unknown",
            "video_title":       currentVideo?.title ?? "unknown",
            "stream_source":     PlaybackURLDiagnostics.safeSummary(lastAttemptedStreamURL),
            "error_message":     error.localizedDescription,
            "error_domain":      nsError.domain,
            "error_code":        "\(nsError.code)",
            "current_time":      "\(Int(currentTime))s",
        ])
        CrashlyticsLogger.sendAutoPlaybackDiagnostic()
    }
}
