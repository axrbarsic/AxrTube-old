import Foundation
import Testing
@testable import iPocketTube
@testable import AxrModels
@testable import AxrNetwork
@testable import AxrStreaming
@testable import AxrYouTube
@testable import iPocketTubeCore

@Suite("Versioned auth transactions")
@MainActor
struct AuthSessionGenerationTests {
    private func makeService(
        store: MemorySecrets = MemorySecrets(),
        serviceName: String = UUID().uuidString
    ) -> (AuthService, TokenManager, MemorySecrets) {
        let manager = TokenManager(keychainService: serviceName, store: store.store)
        return (AuthService(tokenManager: manager), manager, store)
    }

    @Test("Delayed refresh completion after sign out is ignored")
    func delayedRefreshAfterSignOut() async throws {
        let (auth, _, _) = makeService()
        let oldGeneration = auth.authSessionGeneration
        #expect(await auth.commitDeviceCredentials(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            expiry: Date().addingTimeInterval(3_600),
            generation: oldGeneration
        ))

        #expect(await auth.signOut())
        #expect(!(await auth.commitRefreshedCredentials(
            accessToken: "late-access",
            expiry: Date().addingTimeInterval(3_600),
            generation: oldGeneration
        )))
        #expect(auth.authSnapshot.phase == .signedOut)
        #expect(auth.authSnapshot.accessToken == nil)
    }

    @Test("Delayed cookie exchange after sign out is ignored")
    func delayedCookieAfterSignOut() async throws {
        let (auth, _, _) = makeService()
        let oldGeneration = auth.authSessionGeneration
        #expect(await auth.commitDeviceCredentials(
            accessToken: "access",
            refreshToken: "refresh",
            expiry: Date().addingTimeInterval(3_600),
            generation: oldGeneration
        ))

        #expect(await auth.signOut())
        #expect(!(await auth.commitCookieCredentials(
            sapisid: "late-cookie",
            generation: oldGeneration
        )))
        #expect(auth.authSnapshot.sapisid == nil)
    }

    @Test("A stale cookie callback cannot replace a newer signed-in session")
    func staleCookieCannotReplaceNewSession() async throws {
        let (auth, _, _) = makeService()
        let oldGeneration = auth.authSessionGeneration
        #expect(await auth.commitDeviceCredentials(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            expiry: Date().addingTimeInterval(3_600),
            generation: oldGeneration
        ))
        #expect(await auth.signOut())

        let newGeneration = auth.authSessionGeneration
        #expect(await auth.commitDeviceCredentials(
            accessToken: "new-access",
            refreshToken: "new-refresh",
            expiry: Date().addingTimeInterval(3_600),
            generation: newGeneration
        ))
        #expect(await auth.commitCookieCredentials(
            sapisid: "new-cookie",
            generation: newGeneration
        ))
        #expect(!(await auth.commitCookieCredentials(
            sapisid: "stale-cookie",
            generation: oldGeneration
        )))
        #expect(auth.authSnapshot.accessToken == "new-access")
        #expect(auth.authSnapshot.sapisid == "new-cookie")
    }

    @Test("A stale preload completion cannot repopulate account-bound cache")
    func stalePreloadCompletionIsIgnored() async {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("auth-preload-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let cache = VideoPreloadCache(disk: VideoDiskCache(folder: tempDirectory))
        await cache.applyAuthSnapshot(.init(
            generation: 1,
            phase: .signedIn,
            accessToken: "access",
            sapisid: nil
        ))
        let urls = PlaybackTrackingURLs(
            playbackURL: URL(string: "https://example.invalid/playback")!,
            watchtimeURL: URL(string: "https://example.invalid/watchtime")!
        )
        #expect(await cache.save(tracking: urls, for: "video", generation: 1))

        await cache.applyAuthSnapshot(.signedOut(generation: 2))
        #expect(!(await cache.save(tracking: urls, for: "video", generation: 1)))
        let cached = await cache.prepared("video")
        #expect(cached.tracking == nil)
    }

    @Test("A delayed Keychain save cannot survive a newer clear")
    func delayedSecureStoreSaveCannotSurviveClear() async throws {
        let store = MemorySecrets()
        let service = UUID().uuidString
        let manager = TokenManager(keychainService: service, store: store.store)
        #expect(try await manager.setToken(
            access: "old",
            refresh: "refresh",
            expiry: nil,
            accountName: nil,
            avatarURL: nil,
            generation: 1
        ))
        try await manager.clearToken(generation: 2)

        #expect(!(try await manager.setToken(
            access: "late",
            refresh: "late-refresh",
            expiry: nil,
            accountName: nil,
            avatarURL: nil,
            generation: 1
        )))
        let relaunched = TokenManager(keychainService: service, store: store.store)
        #expect(relaunched.initialSnapshot.accessToken == nil)
        #expect(relaunched.initialSnapshot.refreshToken == nil)
    }

    @Test("Reverse-order downstream callback cannot restore auth")
    func reverseOrderDownstreamIsIgnored() async {
        let api = InnerTubeAPI()
        await api.applyAuthSnapshot(.signedOut(generation: 2))
        await api.applyAuthSnapshot(.init(
            generation: 1,
            phase: .signedIn,
            accessToken: "stale",
            sapisid: "stale-cookie"
        ))

        let snapshot = await api.authSnapshot
        #expect(snapshot.generation == 2)
        #expect(snapshot.accessToken == nil)
        #expect(snapshot.sapisid == nil)
    }

    @Test("Cold start after sign out remains signed out")
    func coldStartAfterSignOut() async {
        let store = MemorySecrets()
        let serviceName = UUID().uuidString
        let (auth, _, _) = makeService(store: store, serviceName: serviceName)
        let generation = auth.authSessionGeneration
        #expect(await auth.commitDeviceCredentials(
            accessToken: "access",
            refreshToken: "refresh",
            expiry: Date().addingTimeInterval(3_600),
            generation: generation
        ))
        #expect(await auth.signOut())

        let relaunchedManager = TokenManager(
            keychainService: serviceName,
            store: store.store
        )
        let relaunched = AuthService(tokenManager: relaunchedManager)
        #expect(!relaunched.isSignedIn)
        #expect(relaunched.authSnapshot.phase == .signedOut)
    }

    @Test("Device sign in followed by refresh stays persisted")
    func normalSignInAndRefresh() async {
        let store = MemorySecrets()
        let serviceName = UUID().uuidString
        let (auth, _, _) = makeService(store: store, serviceName: serviceName)
        let generation = auth.authSessionGeneration
        #expect(await auth.commitDeviceCredentials(
            accessToken: "first-access",
            refreshToken: "refresh",
            expiry: Date().addingTimeInterval(3_600),
            generation: generation
        ))
        #expect(await auth.commitRefreshedCredentials(
            accessToken: "refreshed-access",
            expiry: Date().addingTimeInterval(7_200),
            generation: generation
        ))

        let relaunched = TokenManager(
            keychainService: serviceName,
            store: store.store
        )
        #expect(relaunched.initialSnapshot.accessToken == "refreshed-access")
        #expect(relaunched.initialSnapshot.refreshToken == "refresh")
    }

    @Test("Secure-store clear failure is reported and not published as signed out")
    func secureStoreClearFailureIsTruthful() async {
        let store = MemorySecrets()
        let (auth, _, _) = makeService(store: store)
        let generation = auth.authSessionGeneration
        #expect(await auth.commitDeviceCredentials(
            accessToken: "access",
            refreshToken: "refresh",
            expiry: Date().addingTimeInterval(3_600),
            generation: generation
        ))
        store.refuseToDelete()

        #expect(!(await auth.signOut()))
        #expect(auth.authSnapshot.phase == .secureStoreClearFailed)
        #expect(auth.isSignedIn)
        #expect(auth.error != nil)
    }
}
