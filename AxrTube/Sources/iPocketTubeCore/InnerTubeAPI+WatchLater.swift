import Foundation
import os

private let tubeLog = Logger(subsystem: appSubsystem, category: "InnerTube")

extension InnerTubeAPI {
    /// Adds a video to the authenticated user's Watch Later playlist (id "WL").
    /// Uses the TVHTML5 client's `browse_edit_playlist` endpoint with ACTION_ADD_VIDEO,
    /// mirroring the Android iPocketTube `PlaylistPresenter` → `ACTION_ADD_VIDEO` flow.
    /// Requires authentication.
    public func addToWatchLater(videoId: String) async throws {
        var body = makeBody(client: tvClientContext)
        body["playlistId"] = "WL"
        body["actions"] = [["addedVideoId": videoId, "action": "ACTION_ADD_VIDEO"]]
        _ = try await postTV(endpoint: "browse/edit_playlist", body: body, for: .action)
        tubeLog.notice("addToWatchLater videoId=\(videoId, privacy: .public)")
    }

    /// Removes a video from the authenticated user's Watch Later playlist (id \"WL\").
    /// Mirrors `addToWatchLater` but uses `ACTION_REMOVE_VIDEO` + `removedVideoId`.
    /// Requires authentication.
    public func removeFromWatchLater(videoId: String) async throws {
        var body = makeBody(client: tvClientContext)
        body["playlistId"] = "WL"
        body["actions"] = [["removedVideoId": videoId, "action": "ACTION_REMOVE_VIDEO"]]
        _ = try await postTV(endpoint: "browse/edit_playlist", body: body, for: .action)
        tubeLog.notice("removeFromWatchLater videoId=\(videoId, privacy: .public)")
    }

    public func addToWatchLater(videoId: String, expectedAuthGeneration: UInt64) async throws {
        try await editWatchLater(
            action: ["addedVideoId": videoId, "action": "ACTION_ADD_VIDEO"],
            expectedAuthGeneration: expectedAuthGeneration
        )
    }

    public func removeFromWatchLater(videoId: String, expectedAuthGeneration: UInt64) async throws {
        try await editWatchLater(
            action: ["removedVideoId": videoId, "action": "ACTION_REMOVE_VIDEO"],
            expectedAuthGeneration: expectedAuthGeneration
        )
    }

    public func fetchWatchLaterPage(
        continuationToken: String? = nil,
        expectedAuthGeneration: UInt64
    ) async throws -> VideoGroup {
        try Task.checkCancellation()
        let token = try watchLaterBearer(expectedAuthGeneration: expectedAuthGeneration)
        var body = makeBody(client: tvClientContext, continuationToken: continuationToken)
        if continuationToken == nil { body["browseId"] = "VLWL" }
        let response = try await postTV(endpoint: "browse", body: body, explicitBearerToken: token, for: .catalog)
        try Task.checkCancellation()
        _ = try watchLaterBearer(expectedAuthGeneration: expectedAuthGeneration)
        guard response["error"] == nil else {
            throw APIError.unavailable("Watch Later could not be loaded.")
        }
        return try parseVideoGroup(from: response, title: nil)
    }

    /// Reconcile an ambiguous previous add before issuing another mutation.
    public func watchLaterContains(videoId: String, expectedAuthGeneration: UInt64) async throws -> Bool {
        var continuation: String?
        var seenContinuations: Set<String> = []
        repeat {
            let page = try await fetchWatchLaterPage(
                continuationToken: continuation, expectedAuthGeneration: expectedAuthGeneration
            )
            if page.videos.contains(where: { $0.id == videoId }) { return true }
            continuation = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            if let continuation,
               !seenContinuations.insert(continuation).inserted || seenContinuations.count > 250 {
                throw APIError.unavailable("Watch Later reconciliation could not finish.")
            }
        } while continuation != nil
        return false
    }

    private func editWatchLater(action: [String: String], expectedAuthGeneration: UInt64) async throws {
        try Task.checkCancellation()
        let token = try watchLaterBearer(expectedAuthGeneration: expectedAuthGeneration)
        var body = makeBody(client: tvClientContext)
        body["playlistId"] = "WL"
        body["actions"] = [action]
        let response = try await postTV(endpoint: "browse/edit_playlist", body: body, explicitBearerToken: token, for: .action)
        try Task.checkCancellation()
        _ = try watchLaterBearer(expectedAuthGeneration: expectedAuthGeneration)
        guard Self.watchLaterMutationSucceeded(response) else {
            throw APIError.unavailable("YouTube did not confirm the Watch Later change.")
        }
    }

    static func watchLaterMutationSucceeded(_ response: [String: Any]) -> Bool {
        guard response["error"] == nil else { return false }
        if let status = response["status"] as? String {
            return ["STATUS_SUCCEEDED", "STATUS_SUCCESS", "SUCCEEDED", "OK"].contains(status)
        }
        return (response["playlistEditResults"] as? [[String: Any]])?.isEmpty == false
    }
}
