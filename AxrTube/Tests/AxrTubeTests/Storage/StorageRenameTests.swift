import Foundation
import Testing
@testable import AxrModels
@testable import AxrTube
@testable import AxrYouTube

@Suite("Перенос под новые имена") struct StorageRenameTests {
    private let secrets = MemorySecrets()
    private let folder = URL.temporaryDirectory.appending(path: "rename-\(UUID().uuidString)")
    private let defaults = UserDefaults(suiteName: "rename-\(UUID().uuidString)")!
    private var rename: StorageRename { StorageRename(defaults: defaults, keychain: secrets.store, folder: folder) }

    private func write(_ text: String, _ path: String) throws {
        let file = folder.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func text(_ path: String) -> String? { try? String(contentsOf: folder.appending(path: path), encoding: .utf8) }

    @Test func everythingMovesOnce() throws {
        for old in StorageRename.settings.keys { defaults.set(Data(old.utf8), forKey: old) }
        for old in StorageRename.secrets.keys { try secrets.store.write(StorageRename.oldService, old, old) }
        for old in StorageRename.files.keys { try write(old, old) }
        rename.move()
        rename.move()
        for (old, new) in StorageRename.settings {
            #expect(defaults.data(forKey: new) == Data(old.utf8) && defaults.object(forKey: old) == nil)
        }
        for (old, new) in StorageRename.secrets {
            #expect(secrets.store.read(TokenManager.service, new) == old && secrets.store.read(StorageRename.oldService, old) == nil)
        }
        for (old, new) in StorageRename.files { #expect(text(new) == old && text(old) == nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["AxrTube"])
        #expect(TokenManager(keychainService: TokenManager.service, store: secrets.store).initialSnapshot.refreshToken == "st_refresh_token")
    }

    @Test func newerRecordsWin() throws {
        defaults.set("старое", forKey: "st_current_queue")
        defaults.set("новое", forKey: "axr_queue")
        try secrets.store.write(StorageRename.oldService, "st_refresh_token", "старый")
        try secrets.store.write(TokenManager.service, "refresh_token", "новый")
        rename.move()
        #expect(defaults.string(forKey: "axr_queue") == "новое" && defaults.object(forKey: "st_current_queue") == nil)
        #expect(secrets.store.read(TokenManager.service, "refresh_token") == "новый")
    }

    /// Запись не удалась: вход остаётся под старым именем и переедет в следующий раз.
    @Test func failedKeychainKeepsOldSignIn() throws {
        try secrets.store.write(StorageRename.oldService, "st_refresh_token", "r")
        let broken = SecretStore(read: secrets.store.read, write: { _, _, value in if value != nil { throw MemorySecrets.Refusal() } })
        StorageRename(defaults: defaults, keychain: broken, folder: folder).move()
        #expect(secrets.store.read(StorageRename.oldService, "st_refresh_token") == "r")
        rename.move()
        #expect(secrets.store.read(TokenManager.service, "refresh_token") == "r")
    }
}
