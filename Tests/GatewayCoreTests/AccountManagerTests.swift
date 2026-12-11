import Foundation
@testable import GatewayCore
import GatewayTestSupport
import Logging
import TDLibClient
import Testing

@Suite("AccountManager multi-account runtime")
struct AccountManagerTests {
    private static let adminToken = "tgw_" + String(repeating: "M", count: 43)

    private func makeManager(
        initialState: AuthState? = .ready,
        config: Config = Config(apiId: 12345, apiHash: "0123456789abcdef0123456789abcdef")
    ) async throws -> (home: URL, manager: AccountManager, ledger: FakeSessionLedger, secrets: InMemorySecretStore, clock: ManualClock) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tgw-mgr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let paths = Paths(home: home)
        let secrets = InMemorySecretStore()
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))
        var logger = Logger(label: "test.accounts")
        logger.logLevel = .critical
        let registry = try await AccountMigrator.migrateIfNeeded(paths: paths, secrets: secrets, clock: clock, logger: logger)
        let ledger = FakeSessionLedger()
        let manager = AccountManager(
            paths: paths, secrets: secrets, config: config, adminToken: Self.adminToken,
            rateLimiter: RateLimiter(clock: clock), clock: clock, registry: registry,
            sessionFactory: ledger.multiAccountFactory(initialState: initialState),
            logger: logger
        )
        try await manager.start()
        return (home, manager, ledger, secrets, clock)
    }

    @Test func threeConcurrentAccountsIsolateOverlappingChatFolderAndMediaIds() async throws {
        let (home, manager, ledger, _, clock) = try await makeManager(initialState: .ready)
        defer { try? FileManager.default.removeItem(at: home) }

        let (_, a1) = try await manager.createAccount(label: "One")
        let (_, a2) = try await manager.createAccount(label: "Two")
        let (_, a3) = try await manager.createAccount(label: "Three")
        #expect(await manager.primaryAccountId() == a1.id)
        #expect(ledger.live == 3)

        // Populate identical numeric chat_id (-1001001) and folder_id (3) on each account's FakeTDLib.
        for (idx, rt) in [a1, a2, a3].enumerated() {
            let tg = try #require(ledger.sessions(for: rt.id).last)
            let tdlib = try #require(await tg.requesting() as? FakeTDLib)
            await Fixtures.populate(tdlib)
            await tdlib.setMe(userId: Int64(1000 + idx), displayName: "User \(idx + 1)", username: "u\(idx + 1)")
            await tg.set(account: AccountInfo(userId: Int64(1000 + idx), displayName: "User \(idx + 1)", username: "u\(idx + 1)", phoneLast4: "000\(idx + 1)"))
        }

        // Monitor the exact same numeric chat ID (Fixtures.channelId) on a1 and a2 only; leave a3 unmonitored.
        try await a1.monitor.setMonitoredSet(MonitoredSet(chatIds: [Fixtures.channelId]))
        try await a2.monitor.setMonitoredSet(MonitoredSet(chatIds: [Fixtures.channelId]))

        // Record identical media_id "med_shared" in a1 and a2 with distinct filenames.
        try await a1.store.recordMedia(MediaRecord(
            media: Media(mediaId: "med_shared", kind: .photo, mime: "image/jpeg", size: 10, width: 10, height: 10, durationSeconds: nil, fileName: "a1.jpg"),
            remoteId: "r1", uniqueId: "u1"
        ), chatId: Fixtures.channelId)
        try await a2.store.recordMedia(MediaRecord(
            media: Media(mediaId: "med_shared", kind: .photo, mime: "image/jpeg", size: 20, width: 20, height: 20, durationSeconds: nil, fileName: "a2.jpg"),
            remoteId: "r2", uniqueId: "u2"
        ), chatId: Fixtures.channelId)

        // Append events to a1 and a2 independently.
        let chat1 = ChatSummary(id: Fixtures.channelId, type: .channel, title: "Chat A1", username: nil)
        let msg1 = Message(id: 50, chatId: Fixtures.channelId, sender: Sender(type: .user, id: 1, displayName: "A1", username: nil, isBot: false),
                           date: clock.now, editDate: nil, isOutgoing: false, text: "hello from a1", entities: [],
                           replyTo: nil, forwardFrom: nil, media: [], mediaGroupId: nil, link: nil, rawContentType: "messageText")
        _ = try await a1.eventLog.append(Event(type: .messageNew, occurredAt: clock.now, recordedAt: clock.now, chat: chat1, payload: .message(msg1)))

        let chat2 = ChatSummary(id: Fixtures.channelId, type: .channel, title: "Chat A2", username: nil)
        let msg2 = Message(id: 50, chatId: Fixtures.channelId, sender: Sender(type: .user, id: 2, displayName: "A2", username: nil, isBot: false),
                           date: clock.now, editDate: nil, isOutgoing: false, text: "hello from a2", entities: [],
                           replyTo: nil, forwardFrom: nil, media: [], mediaGroupId: nil, link: nil, rawContentType: "messageText")
        _ = try await a2.eventLog.append(Event(type: .messageNew, occurredAt: clock.now, recordedAt: clock.now, chat: chat2, payload: .message(msg2)))

        // Verify complete isolation across all three accounts.
        let types: Set<EventType> = [.messageNew]
        let e1 = try await a1.eventLog.page(since: 0, limit: 10, types: types, chatIds: nil)
        let e2 = try await a2.eventLog.page(since: 0, limit: 10, types: types, chatIds: nil)
        let e3 = try await a3.eventLog.page(since: 0, limit: 10, types: types, chatIds: nil)
        #expect(e1.events.count == 1 && e1.events[0].json(accountId: a1.id)["account_id"] == .string(a1.id))
        #expect(e2.events.count == 1 && e2.events[0].json(accountId: a2.id)["account_id"] == .string(a2.id))
        #expect(e3.events.isEmpty)
        #expect(try await a1.store.media("med_shared")?.media.fileName == "a1.jpg")
        #expect(try await a2.store.media("med_shared")?.media.fileName == "a2.jpg")
        #expect(try await a3.store.media("med_shared") == nil)

        await manager.shutdown()
        #expect(ledger.live == 0)
    }

    @Test func qrPassesOtherUserIdsAndDuplicateUserIdIsRejected() async throws {
        let (home, manager, ledger, _, _) = try await makeManager(initialState: .waitPhoneNumber)
        defer { try? FileManager.default.removeItem(at: home) }

        let (_, first) = try await manager.createAccount(label: "Personal")
        let tg1 = try #require(ledger.sessions(for: first.id).last)
        await tg1.set(state: .ready)
        await tg1.set(account: AccountInfo(userId: 555_001, displayName: "Ada", username: "ada", phoneLast4: "1111"))
        try await manager.reconcileReadyAccount(first.id)

        let (_, second) = try await manager.createAccount(label: "Duplicate")
        let tg2 = try #require(ledger.sessions(for: second.id).last)
        await tg2.set(state: .waitPhoneNumber)

        // Requesting QR on the second account passes first's user_id in other_user_ids.
        let others = await manager.otherUserIds(excluding: second.id)
        #expect(others == [555_001])
        try await second.telegram.requestQr(otherUserIds: others)
        #expect(await tg2.lastQrOtherUserIds == [555_001])

        // Simulate second signing into the exact same Telegram user_id (555_001).
        await tg2.set(state: .ready)
        await tg2.set(account: AccountInfo(userId: 555_001, displayName: "Ada", username: "ada", phoneLast4: "1111"))

        do {
            try await manager.reconcileReadyAccount(second.id)
            Issue.record("Expected duplicate_account error")
        } catch let error as APIError {
            #expect(error.status == 409)
            #expect(error.code == "duplicate_account")
            #expect(error.details["existing_account_id"] == .string(first.id))
        }
        // Verify first account is untouched and second was logged out + recorded the duplicate error.
        #expect(await first.telegram.authState() == .ready)
        #expect(await tg2.calls.contains("logout"))
        let recordedErr = await manager.authError(for: second.id)
        #expect(recordedErr?.code == "duplicate_account")
        #expect(recordedErr?.details["existing_account_id"] == .string(first.id))

        await manager.shutdown()
    }

    @Test func deleteAccountCleansUpDirectoryKeyAndPromotesPrimary() async throws {
        let (home, manager, ledger, secrets, _) = try await makeManager(initialState: .ready)
        defer { try? FileManager.default.removeItem(at: home) }

        let (_, a1) = try await manager.createAccount(label: "Primary")
        let (_, a2) = try await manager.createAccount(label: "Secondary")
        #expect(await manager.primaryAccountId() == a1.id)
        // Seed a DB key for a1 to verify delete removes it.
        _ = try Secrets.databaseKey(secrets, accountId: a1.id)
        #expect(try secrets.read(Secrets.databaseKeyAccount(for: a1.id)) != nil)
        let a1Home = try #require(a1.paths?.home)
        #expect(FileManager.default.fileExists(atPath: a1Home.path))

        try await manager.deleteAccount(a1.id, force: true)
        #expect(!FileManager.default.fileExists(atPath: a1Home.path))
        #expect(try secrets.read(Secrets.databaseKeyAccount(for: a1.id)) == nil)
        #expect(await manager.runtime(for: a1.id) == nil)
        #expect(await manager.primaryAccountId() == a2.id)
        #expect(ledger.live == 1)

        await manager.shutdown()
    }

    @Test func pendingAccountCapEnforcedAtFive() async throws {
        let (home, manager, _, _, _) = try await makeManager(initialState: .waitPhoneNumber)
        defer { try? FileManager.default.removeItem(at: home) }

        for i in 1...5 {
            _ = try await manager.createAccount(label: "Pending \(i)")
        }
        do {
            _ = try await manager.createAccount(label: "Too many")
            Issue.record("Expected 6th pending account to throw too_many_pending_accounts")
        } catch let error as APIError {
            #expect(error.status == 409)
            #expect(error.code == "too_many_pending_accounts")
        }

        await manager.shutdown()
    }
}
