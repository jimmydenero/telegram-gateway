import Foundation
@testable import GatewayCore
import GatewayTestSupport
import Logging
import Testing

@Suite("Account migration and registry")
struct AccountMigrationTests {
    private func makeTempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tgw-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func quietLogger() -> Logger {
        var logger = Logger(label: "test.migration")
        logger.logLevel = .critical
        return logger
    }

    @Test func freshInstallInitializesEmptyRegistry() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = Paths(home: home)
        let secrets = FileSecretStore(path: paths.secrets)
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))

        let registry = try await AccountMigrator.migrateIfNeeded(paths: paths, secrets: secrets, clock: clock, logger: quietLogger())
        #expect(registry.version == 1)
        #expect(registry.primaryAccountId == nil)
        #expect(registry.accounts.isEmpty)
        #expect(FileManager.default.fileExists(atPath: paths.accountsRegistry.path))
        #expect(FileManager.default.fileExists(atPath: paths.accountsDir.path))
    }

    @Test func legacySingleAccountMigratesZeroLossWithMediaRewriteAndKeyPreservation() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = Paths(home: home)
        let fm = FileManager.default
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))

        // Populate a legacy single-account layout at root.
        try fm.createDirectory(at: paths.tdlibFiles, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.uploads, withIntermediateDirectories: true)
        try Data("binlog-bytes".utf8).write(to: paths.tdlib.appendingPathComponent("td.binlog"))
        try Data("encrypted-db".utf8).write(to: paths.tdlib.appendingPathComponent("db.sqlite"))
        let legacyPhoto = paths.tdlibFiles.appendingPathComponent("photo_1.jpg")
        try Data("jpeg-bytes".utf8).write(to: legacyPhoto)
        try Data("upload-tmp".utf8).write(to: paths.uploads.appendingPathComponent("up1.bin"))

        // Legacy secrets.json with tdlib-db-key.
        let secrets = FileSecretStore(path: paths.secrets)
        let legacyKey = Data(repeating: 0x42, count: 32)
        try secrets.write(Secrets.databaseKeyAccount, legacyKey)

        // Legacy gateway.sqlite with a media row referencing root tdlib/files.
        do {
            let legacyStore = try Store.open(databaseURL: paths.database)
            try await legacyStore.setMonitoredSet(MonitoredSet(chatIds: [-1001234]), now: clock.now)
            let media = Media(mediaId: "med_legacy", kind: .photo, mime: "image/jpeg", size: 10, width: 100, height: 100, durationSeconds: nil, fileName: "photo_1.jpg")
            try await legacyStore.recordMedia(MediaRecord(media: media, remoteId: "rem_1", uniqueId: "u_1"), chatId: -1001234)
            try await legacyStore.setMediaCached("med_legacy", localPath: legacyPhoto.path, bytes: 10, servedAt: clock.now)
        }
        // Create sibling -wal/-shm files to confirm they move atomically with gateway.sqlite.
        let walPath = paths.database.path + "-wal"
        let shmPath = paths.database.path + "-shm"
        let hadWal = fm.fileExists(atPath: walPath)
        if !hadWal {
            try Data().write(to: URL(fileURLWithPath: walPath))
            try Data().write(to: URL(fileURLWithPath: shmPath))
        }

        // Run zero-loss migration.
        let registry = try await AccountMigrator.migrateIfNeeded(paths: paths, secrets: secrets, clock: clock, logger: quietLogger())
        #expect(registry.primaryAccountId == Identifiers.defaultAccountId)
        #expect(registry.accounts.count == 1)
        #expect(registry.accounts[0].id == "default")

        let accountPaths = paths.account("default")
        // Verify files moved into accounts/default/.
        #expect(!fm.fileExists(atPath: paths.tdlib.path))
        #expect(!fm.fileExists(atPath: paths.database.path))
        #expect(!fm.fileExists(atPath: paths.uploads.path))
        #expect(fm.fileExists(atPath: accountPaths.tdlib.appendingPathComponent("td.binlog").path))
        #expect(fm.fileExists(atPath: accountPaths.tdlib.appendingPathComponent("db.sqlite").path))
        #expect(fm.fileExists(atPath: accountPaths.tdlibFiles.appendingPathComponent("photo_1.jpg").path))
        #expect(fm.fileExists(atPath: accountPaths.uploads.appendingPathComponent("up1.bin").path))
        #expect(fm.fileExists(atPath: accountPaths.database.path))
        #expect(!fm.fileExists(atPath: walPath))
        #expect(!fm.fileExists(atPath: shmPath))

        // Verify secrets: copied to tdlib-db-key:default AND legacy key preserved intact.
        #expect(try secrets.read(Secrets.databaseKeyAccount(for: "default")) == legacyKey)
        #expect(try secrets.read(Secrets.databaseKeyAccount) == legacyKey)

        // Verify SQLite opens cleanly and media.local_path was rewritten to accounts/default/tdlib/files/...
        let migratedStore = try Store.open(databaseURL: accountPaths.database)
        let monitored = try await migratedStore.monitoredSet()
        #expect(monitored.chatIds == [-1001234])
        let media = try await migratedStore.media("med_legacy")
        #expect(media?.localPath == accountPaths.tdlibFiles.appendingPathComponent("photo_1.jpg").path)

        // Re-running migration is idempotent.
        let again = try await AccountMigrator.migrateIfNeeded(paths: paths, secrets: secrets, clock: clock, logger: quietLogger())
        #expect(again == registry)
        #expect(!fm.fileExists(atPath: paths.migrationState.path))
    }

    @Test func crashRecoveryResumesPartialMigration() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = Paths(home: home)
        let fm = FileManager.default
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))
        let accountPaths = paths.account("default")

        // Simulate crash halfway through: key copied and tdlib/ already moved, gateway.sqlite still at root,
        // accounts.json not written yet, with .migration-state.json checkpoint on disk.
        try fm.createDirectory(at: accountPaths.tdlibFiles, withIntermediateDirectories: true)
        try Data("binlog".utf8).write(to: accountPaths.tdlib.appendingPathComponent("td.binlog"))
        do {
            let legacyStore = try Store.open(databaseURL: paths.database)
            try await legacyStore.setMonitoredSet(MonitoredSet(chatIds: [-1009999]), now: clock.now)
        }

        let secrets = FileSecretStore(path: paths.secrets)
        let key = Data(repeating: 0x77, count: 32)
        try secrets.write(Secrets.databaseKeyAccount, key)
        try secrets.write(Secrets.databaseKeyAccount(for: "default"), key)

        try Data(#"{"step":"tdlib_moved","target":"default"}"#.utf8).write(to: paths.migrationState)

        let registry = try await AccountMigrator.migrateIfNeeded(paths: paths, secrets: secrets, clock: clock, logger: quietLogger())
        #expect(registry.primaryAccountId == "default")
        #expect(fm.fileExists(atPath: accountPaths.database.path))
        #expect(!fm.fileExists(atPath: paths.database.path))
        #expect(!fm.fileExists(atPath: paths.migrationState.path))
        let reopened = try Store.open(databaseURL: accountPaths.database)
        #expect(try await reopened.monitoredSet().chatIds == [-1009999])
    }

    @Test func accountIdValidationAndFormat() {
        #expect(Identifiers.isValidAccountId("default"))
        #expect(Identifiers.isValidAccountId("acc_a1b2c3d4e5f6"))
        #expect(Identifiers.isValidAccountId("work-acct_1"))
        #expect(!Identifiers.isValidAccountId(""))
        #expect(!Identifiers.isValidAccountId("Default"))
        #expect(!Identifiers.isValidAccountId("12345"))
        #expect(!Identifiers.isValidAccountId("-10012345"))
        #expect(!Identifiers.isValidAccountId("../etc"))
        #expect(!Identifiers.isValidAccountId(String(repeating: "a", count: 65)))

        let generated = Identifiers.accountId()
        #expect(generated.hasPrefix("acc_"))
        #expect(generated.count == 16)
        #expect(Identifiers.isValidAccountId(generated))
    }
}
