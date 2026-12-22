import AVFoundation
import Foundation
import Testing
@testable import iPocketTube
@testable import iPocketTubeCore

@Suite("Playback opening identity", .serialized)
@MainActor
struct PlayerOpeningSessionTests {
    @Test func sourceEqualityIgnoresMetadataButNotFileOrKind() {
        var original = Video(id: "same-video", title: "Original", channelTitle: "Fixture")
        var updated = original
        updated.title = "New title"
        #expect(original.hasSamePlaybackSource(as: updated))

        original.localFileURL = URL(fileURLWithPath: "/fixture/audio.m4a")
        original.localMediaKind = .audio
        #expect(!original.hasSamePlaybackSource(as: updated))

        updated.localMediaKind = .audio
        updated.localFileURL = URL(fileURLWithPath: "/fixture/unused/../audio.m4a")
        #expect(original.hasSamePlaybackSource(as: updated))

        updated.localMediaKind = .video
        #expect(!original.hasSamePlaybackSource(as: updated))
        updated.localMediaKind = .audio
        updated.localFileURL = URL(fileURLWithPath: "/fixture/replacement.m4a")
        #expect(!original.hasSamePlaybackSource(as: updated))
    }

    @Test func sameIDCanSelectAnotherLocalFileWhileLoadingOrAfterParking() async throws {
        // Both files use the existing authorized fixture; distinct paths are
        // sufficient to detect whether AVPlayer's asset was actually replaced.
        let fixture = try #require(Bundle.module.url(forResource: "progressive-audio", withExtension: "m4a"))
        let directory = URL.documentsDirectory.appending(path: "SmartTubeDownloads")
            .appending(path: "opening-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstURL = directory.appending(path: "first.m4a")
        let secondURL = directory.appending(path: "second.m4a")
        try FileManager.default.copyItem(at: fixture, to: firstURL)
        try FileManager.default.copyItem(at: fixture, to: secondURL)

        var first = Video(id: "opening-test", title: "Fixture", channelTitle: "Tests")
        first.localFileURL = firstURL
        first.localMediaKind = .audio
        var second = first
        second.localFileURL = secondURL
        let vm = PlaybackViewModel()
        vm.settings.historyState = .disabled
        vm.player.isMuted = true
        defer { vm.stop(discardItem: true) }

        vm.load(video: first)
        #expect(vm.isLoading)
        vm.load(video: second)
        #expect(vm.currentVideo?.localFileURL == secondURL)
        try await waitUntil { vm.player.currentItem?.status == .readyToPlay }
        let secondItem = try #require(vm.player.currentItem)
        #expect((secondItem.asset as? AVURLAsset)?.url.resolvingSymlinksInPath() == secondURL.resolvingSymlinksInPath())

        vm.stop()
        #expect(vm.player.currentItem === secondItem)
        vm.load(video: first)
        #expect(vm.player.currentItem !== secondItem)
        try await waitUntil { vm.player.currentItem?.status == .readyToPlay }
        let firstItem = try #require(vm.player.currentItem)
        #expect((firstItem.asset as? AVURLAsset)?.url.resolvingSymlinksInPath() == firstURL.resolvingSymlinksInPath())
    }

    #if os(iOS)
    @Test func oldCoverDismissalCannotMinimizeNewRequestForTheSameVideo() throws {
        let store = PlayerStateStore(api: InnerTubeAPI())
        let video = Video(id: "opening-test", title: "Fixture", channelTitle: "Tests")
        defer { store.stop(discardItem: true) }

        store.play(video: video)
        let older = try #require(store.playerCoverRequest?.id)
        store.minimize()
        store.expand()
        let newer = try #require(store.playerCoverRequest?.id)
        #expect(older != newer)
        store.playerCoverDidDismiss(older)
        #expect(store.presentation == .fullScreen)
        #expect(store.playerCoverRequest?.id == newer)
        store.playerCoverDidDismiss(newer)
        #expect(store.presentation == .miniPlayer)
    }

    @Test func appPlayerUsesPersistedSettingsBeforeTheWatchPageExists() async throws {
        let suite = "PlayerOpeningSessionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = SettingsStore(defaults: defaults)
        saved.settings.backgroundPlaybackEnabled = false
        saved.settings.historyState = .disabled
        let reloaded = SettingsStore(defaults: defaults)
        let store = PlayerStateStore(api: InnerTubeAPI(), settingsStore: reloaded)

        #expect(store.presentation == .hidden)
        #expect(!store.vm.settings.backgroundPlaybackEnabled)
        #expect(store.vm.settings.historyState == .disabled)
        reloaded.settings.backgroundPlaybackEnabled = true
        try await waitUntil { store.vm.settings.backgroundPlaybackEnabled }
    }
    #endif

    private func waitUntil(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition())
    }
}
