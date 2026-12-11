import Foundation
import GatewayCore
import GatewayServer
import GatewayTestSupport
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import HummingbirdWSTesting
import Logging
import NIOCore
import TDLibClient
import Testing
import WSCore

/// Multi-account server harness backed by isolated temp directory, InMemorySecretStore, and FakeTDLib.
struct MultiAccountApp {
    static let adminToken = "tgw_" + String(repeating: "X", count: 43)

    let home: URL
    let clock: ManualClock
    let ledger: FakeSessionLedger
    let accounts: AccountManager
    let deps: Dependencies
    let application: Application<RouterResponder<GatewayRequestContext>>

    init(initialState: AuthState? = .ready) async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("tgw-srv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let paths = Paths(home: home)
        let secrets = InMemorySecretStore()
        clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))
        let config = Config(apiId: 12345, apiHash: "0123456789abcdef0123456789abcdef")
        var logger = Logger(label: "test.multi")
        logger.logLevel = .error
        let registry = try await AccountMigrator.migrateIfNeeded(paths: paths, secrets: secrets, clock: clock, logger: logger)
        let rateLimiter = RateLimiter(clock: clock)
        ledger = FakeSessionLedger()
        accounts = AccountManager(
            paths: paths, secrets: secrets, config: config, adminToken: Self.adminToken,
            rateLimiter: rateLimiter, clock: clock, registry: registry,
            sessionFactory: ledger.multiAccountFactory(initialState: initialState),
            logger: logger
        )
        try await accounts.start()
        deps = Dependencies(
            accounts: accounts, rateLimiter: rateLimiter, clock: clock, config: config, startedAt: clock.now, logger: logger
        )
        application = GatewayServer.buildApplication(deps: deps, port: 0, logger: logger)
    }

    func populate(_ accountId: String, userId: Int64) async throws {
        let tg = try #require(ledger.sessions(for: accountId).last)
        if let tdlib = await tg.requesting() as? FakeTDLib {
            await Fixtures.populate(tdlib)
        }
        await tg.set(state: .ready)
        await tg.set(account: AccountInfo(userId: userId, displayName: "User \(accountId)", username: "u_\(accountId)", phoneLast4: "4567"))
    }

    func cleanup() async {
        await accounts.shutdown()
        try? FileManager.default.removeItem(at: home)
    }
}

@Suite("Multi-account HTTP & WebSocket routes")
struct MultiAccountRouteTests {
    @Test func accountLifecycleCrudAndPrimaryPromotion() async throws {
        let app = try await MultiAccountApp()
        defer { Task { await app.cleanup() } }
        try await app.application.test(.router) { client in
            // Starts empty; /v1/accounts requires admin token.
            let unauth = try await client.call(.get, "/v1/accounts")
            #expect(unauth.status == 401 && unauth.code == "missing_token")

            let empty = try await client.call(.get, "/v1/accounts", token: MultiAccountApp.adminToken)
            #expect(empty.status == 200)
            #expect(empty.json["primary_account_id"] == .null)
            #expect(empty.json["accounts"]?.arrayValue?.isEmpty == true)

            // Create two accounts.
            let c1 = try await client.call(.post, "/v1/accounts", token: MultiAccountApp.adminToken, body: ["label": "Personal"])
            #expect(c1.status == 201)
            let id1 = try #require(c1.json["account"]?["id"]?.stringValue)
            #expect(id1.hasPrefix("acc_"))
            #expect(c1.json["account"]?["label"] == "Personal")
            #expect(c1.json["account"]?["is_primary"] == true)

            let c2 = try await client.call(.post, "/v1/accounts", token: MultiAccountApp.adminToken, body: ["label": "Work"])
            #expect(c2.status == 201)
            let id2 = try #require(c2.json["account"]?["id"]?.stringValue)
            #expect(c2.json["account"]?["is_primary"] == false)

            // Health reports total and ready account counts.
            let health = try await client.call(.get, "/v1/health")
            #expect(health.status == 200)
            #expect(health.json["accounts_count"] == 2)
            #expect(health.json["ready_accounts_count"] == 2)

            // PATCH label and promote id2 to primary.
            let patched = try await client.call(.patch, "/v1/accounts/\(id2)", token: MultiAccountApp.adminToken, body: ["label": "Sales", "primary": true])
            #expect(patched.status == 200)
            #expect(patched.json["account"]?["label"] == "Sales")
            #expect(patched.json["account"]?["is_primary"] == true)
            #expect(patched.json["primary_account_id"] == .string(id2))

            // Invalid or unknown account id.
            let badId = try await client.call(.get, "/v1/accounts/INVALID_UPPER", token: MultiAccountApp.adminToken)
            #expect(badId.status == 400)
            let missing = try await client.call(.get, "/v1/accounts/acc_deadbeef0000", token: MultiAccountApp.adminToken)
            #expect(missing.status == 404 && missing.code == "account_not_found")

            // DELETE primary (id2) promotes id1 back to primary.
            let deleted = try await client.call(.delete, "/v1/accounts/\(id2)?force=true", token: MultiAccountApp.adminToken)
            #expect(deleted.status == 204)
            let listed = try await client.call(.get, "/v1/accounts", token: MultiAccountApp.adminToken)
            #expect(listed.json["primary_account_id"] == .string(id1))
            #expect(listed.json["accounts"]?.arrayValue?.count == 1)
        }
    }

    @Test func scopedRoutesCrossAccountIsolationAndLegacyCompatibility() async throws {
        let app = try await MultiAccountApp()
        defer { Task { await app.cleanup() } }
        try await app.application.test(.router) { client in
            // Legacy admin route lazily creates "default" when zero accounts exist.
            let legacyStatus = try await client.call(.get, "/v1/admin/status", token: MultiAccountApp.adminToken)
            #expect(legacyStatus.status == 200)
            #expect(legacyStatus.json["primary_account_id"] == "default")
            #expect(legacyStatus.json["account_id"] == "default")

            // Create a second account.
            let c2 = try await client.call(.post, "/v1/accounts", token: MultiAccountApp.adminToken, body: ["label": "Second"])
            let id2 = try #require(c2.json["account"]?["id"]?.stringValue)
            try await app.populate("default", userId: 1001)
            try await app.populate(id2, userId: 1002)

            // Monitor Fixtures.channelId on BOTH accounts.
            let m1 = try await client.call(.put, "/v1/accounts/default/admin/monitored-chats", token: MultiAccountApp.adminToken,
                                           body: ["chat_ids": [.id(Fixtures.channelId)], "folder_ids": []])
            #expect(m1.status == 200)
            let m2 = try await client.call(.put, "/v1/accounts/\(id2)/admin/monitored-chats", token: MultiAccountApp.adminToken,
                                           body: ["chat_ids": [.id(Fixtures.channelId)], "folder_ids": []])
            #expect(m2.status == 200)

            // Append distinct events on each account.
            let rt1 = try #require(await app.accounts.runtime(for: "default"))
            let rt2 = try #require(await app.accounts.runtime(for: id2))
            let summary = ChatSummary(id: Fixtures.channelId, type: .channel, title: "Acme", username: "acme")
            let msg1 = Message(id: 101, chatId: Fixtures.channelId, sender: Sender(type: .chat, id: Fixtures.channelId, displayName: "Acme", username: nil, isBot: nil),
                               date: app.clock.now, editDate: nil, isOutgoing: false, text: "only-on-default", entities: [],
                               replyTo: nil, forwardFrom: nil, media: [], mediaGroupId: nil, link: nil, rawContentType: "messageText")
            let msg2 = Message(id: 202, chatId: Fixtures.channelId, sender: Sender(type: .chat, id: Fixtures.channelId, displayName: "Acme", username: nil, isBot: nil),
                               date: app.clock.now, editDate: nil, isOutgoing: false, text: "only-on-second", entities: [],
                               replyTo: nil, forwardFrom: nil, media: [], mediaGroupId: nil, link: nil, rawContentType: "messageText")
            _ = try await rt1.eventLog.append(Event(type: .messageNew, occurredAt: app.clock.now, recordedAt: app.clock.now, chat: summary, payload: .message(msg1)))
            _ = try await rt2.eventLog.append(Event(type: .messageNew, occurredAt: app.clock.now, recordedAt: app.clock.now, chat: summary, payload: .message(msg2)))

            // Issue an app grant token on "default" and another on id2.
            let grant1 = try await rt1.grants.create(name: "App1", description: "d1", scopes: [.messagesRead, .chatsRead, .historyRead], chats: .list([Fixtures.channelId]), webhookUrl: nil)
            let grant2 = try await rt2.grants.create(name: "App2", description: "d2", scopes: [.messagesRead, .chatsRead, .historyRead], chats: .list([Fixtures.channelId]), webhookUrl: nil)

            // Cross-account token isolation: grant1 cannot call /v1/accounts/<id2>/* (401 invalid_token).
            let cross = try await client.call(.get, "/v1/accounts/\(id2)/events", token: grant1.token)
            #expect(cross.status == 401 && cross.code == "invalid_token")

            // Scoped events on each account carry additive account_id and only that account's messages.
            let ev1 = try await client.call(.get, "/v1/accounts/default/events", token: grant1.token)
            #expect(ev1.status == 200)
            let arr1 = try #require(ev1.json["events"]?.arrayValue)
            #expect(arr1.contains { $0["message"]?["text"] == "only-on-default" && $0["account_id"] == "default" })
            #expect(!arr1.contains { $0["message"]?["text"] == "only-on-second" })

            let ev2 = try await client.call(.get, "/v1/accounts/\(id2)/events", token: grant2.token)
            #expect(ev2.status == 200)
            let arr2 = try #require(ev2.json["events"]?.arrayValue)
            #expect(arr2.contains { $0["message"]?["text"] == "only-on-second" && $0["account_id"] == .string(id2) })
            #expect(!arr2.contains { $0["message"]?["text"] == "only-on-default" })

            // Promote id2 to primary, and verify legacy unscoped /v1/me and /v1/events for grant1
            // STILL resolve to grant1's owning account ("default"), NOT the new primary!
            _ = try await client.call(.patch, "/v1/accounts/\(id2)", token: MultiAccountApp.adminToken, body: ["primary": true])
            let me1 = try await client.call(.get, "/v1/me", token: grant1.token)
            #expect(me1.status == 200 && me1.json["grant"]?["account_id"] == "default")
            let legacyEv1 = try await client.call(.get, "/v1/events", token: grant1.token)
            #expect(legacyEv1.status == 200)
            #expect(legacyEv1.json["events"]?.arrayValue?.contains { $0["message"]?["text"] == "only-on-default" } == true)
            #expect(legacyEv1.json["events"]?.arrayValue?.contains { $0["message"]?["text"] == "only-on-second" } == false)

            // Both /v1/accounts/:id/admin/auth and /v1/accounts/:id/auth work.
            let authAdmin = try await client.call(.get, "/v1/accounts/\(id2)/admin/auth", token: MultiAccountApp.adminToken)
            let authAlias = try await client.call(.get, "/v1/accounts/\(id2)/auth", token: MultiAccountApp.adminToken)
            #expect(authAdmin.status == 200 && authAdmin.json["auth_state"] == "ready")
            #expect(authAlias.status == 200 && authAlias.json["auth_state"] == "ready")

            // Search route works under account scope.
            let search = try await client.call(.get, "/v1/accounts/\(id2)/messages/search?q=release", token: grant2.token)
            #expect(search.status == 200)
        }
    }

    @Test func fiveConcurrentAdminWebSocketsAcrossFiveAccountsSucceedWithoutCollision() async throws {
        let app = try await MultiAccountApp()
        defer { Task { await app.cleanup() } }
        var ids: [String] = []
        for i in 1...5 {
            let (_, rt) = try await app.accounts.createAccount(label: "Acct \(i)")
            ids.append(rt.id)
        }
        let accountIds = ids

        // Open 5 concurrent admin WebSockets (one per account). Previously a global `ws:admin` cap
        // of 4 rejected the 5th connection with 4409; per-account keying allows all 5 simultaneously.
        try await app.application.test(.live) { client in
            let allOpened = AsyncStream.makeStream(of: String.self)
            let release = ShutdownSignal()
            try await withThrowingTaskGroup(of: WebSocketCloseFrame?.self) { group in
                for id in accountIds {
                    group.addTask {
                        try await client.ws(
                            "/v1/accounts/\(id)/events/stream",
                            configuration: .init(additionalHeaders: [.authorization: "Bearer \(MultiAccountApp.adminToken)"])
                        ) { inbound, outbound, _ in
                            var messages = inbound.messages(maxSize: 1 << 20).makeAsyncIterator()
                            let first = try await WebSocketTests.frames(&messages) { _ in true }
                            #expect(first.first?["type"] == "caught_up")
                            let wait = await release.subscribe()
                            allOpened.continuation.yield(id)
                            for await _ in wait { break }
                            try await outbound.close(.normalClosure, reason: nil)
                        }
                    }
                }
                var opened: Set<String> = []
                var iter = allOpened.stream.makeAsyncIterator()
                while opened.count < 5, let id = await iter.next() {
                    opened.insert(id)
                }
                #expect(opened.count == 5)
                await release.trigger()
                for try await close in group {
                    #expect(close?.closeCode == .normalClosure)
                }
            }
        }
    }
}
