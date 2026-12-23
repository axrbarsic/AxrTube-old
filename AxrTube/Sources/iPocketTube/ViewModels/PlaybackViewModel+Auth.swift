import Foundation
import os
import iPocketTubeCore

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - Auth Token

extension PlaybackViewModel {

    public func applyAuthSnapshot(_ snapshot: AuthSessionSnapshot) {
        if let current = authSnapshotGeneration, snapshot.generation <= current { return }
        let wasAuthenticated = hasAuthToken
        authSnapshotGeneration = snapshot.generation
        hasAuthToken = snapshot.accessToken != nil

        if snapshot.accessToken == nil {
            // The tracker is synchronous and long-lived. Clear it before any
            // asynchronous propagation so an old Phase 2 callback cannot ping
            // account-bound URLs across the sign-out boundary.
            tracker.setTrackingURLs(nil)
        }

        authPropagationTask?.cancel()
        authPropagationTask = Task {
            await api.applyAuthSnapshot(snapshot)
            await VideoPreloadCache.shared.applyAuthSnapshot(snapshot)
            guard !Task.isCancelled else { return }
            if wasAuthenticated, snapshot.accessToken == nil {
                await VideoPreloadCache.shared.forgetAccount()
            } else if wasAuthenticated, snapshot.accessToken != nil {
                await VideoPreloadCache.shared.forgetTracking()
            }
        }
        if wasAuthenticated, snapshot.accessToken != nil {
            tracker.setTrackingURLs(nil)
        }
    }
}
