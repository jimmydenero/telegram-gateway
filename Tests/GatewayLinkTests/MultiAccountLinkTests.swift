import Foundation
import GatewayCore
@testable import GatewayLink
import GatewayServer
import GatewayTestSupport
import Logging
import TDLibClient
import Testing

@Suite("Multi-account GatewayLink")
struct MultiAccountLinkTests {
    private static let adminToken = "tgw_" + String(repeating: "L", count: 43)
    private static let linkToken = "vgl_" + String(repeating: "m", count: 43)

    @Test func linkPolicyRejectsScopedEventStream() {
        let denied = LinkPolicy.check(method: "GET", path: "/v1/accounts/default/events/stream")
        #expect(denied != nil)
        #expect(denied?.status == 400 && denied?.code == "invalid_request")

        let allowed = LinkPolicy.check(method: "GET", path: "/v1/accounts/default/admin/status")
        #expect(allowed == nil)
    }

    @Test func helloAccountsConcurrentSubscribeRequestsAndRemovedAuthState() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tgw-link-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let paths = Paths(home: home)
        let secrets = InMemorySecretStore()
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_790_000_000))
        let config = Config(apiId: 12345, apiHash: "0123456789abcdef0123456789abcdef")
        var logger = Logger(label: "test.link.multi")
        logger.logLevel = .critical
        let registry = try await AccountMigrator.migrateIfNeeded(paths: paths, secrets: secrets, clock: clock, logger: logger)
        let rateLimiter = RateLimiter(clock: clock)
        let ledger = FakeSessionLedger()
        let accounts = AccountManager(
            paths: paths, secrets: secrets, config: config, adminToken: Self.adminToken,
            rateLimiter: rateLimiter, clock: clock, registry: registry,
            sessionFactory: ledger.multiAccountFactory(initialState: .ready),
            logger: logger
        )
        try await accounts.start()
        defer {
            Task {
                await accounts.shutdown()
                try? FileManager.default.removeItem(at: home)
            }
        }

        let (_, rt1) = try await accounts.createAccount(id: "default", label: "Personal", setPrimary: true)
        let (_, rt2) = try await accounts.createAccount(label: "Work")
        let id2 = rt2.id
        if let tg1 = ledger.sessions(for: "default").last {
            if let tdlib = await tg1.requesting() as? FakeTDLib { await Fixtures.populate(tdlib) }
            await tg1.set(account: AccountInfo(userId: 111, displayName: "Name default", username: "u_default", phoneLast4: "4567", phoneNumber: "+15550000001"))
        }
        if let tg2 = ledger.sessions(for: id2).last {
            if let tdlib = await tg2.requesting() as? FakeTDLib { await Fixtures.populate(tdlib) }
            await tg2.set(account: AccountInfo(userId: 222, displayName: "Name work", username: "u_work", phoneLast4: "4567", phoneNumber: "+15550000002"))
        }

        // Seed 1 event on each account.
        let chat = ChatSummary(id: Fixtures.channelId, type: .channel, title: "Acme", username: "acme")
        let msg1 = Message(id: 1, chatId: Fixtures.channelId, sender: Sender(type: .chat, id: Fixtures.channelId, displayName: "Acme", username: nil, isBot: nil),
                           date: clock.now, editDate: nil, isOutgoing: false, text: "from-default", entities: [],
                           replyTo: nil, forwardFrom: nil, media: [], mediaGroupId: nil, link: nil, rawContentType: "messageText")
        let msg2 = Message(id: 2, chatId: Fixtures.channelId, sender: Sender(type: .chat, id: Fixtures.channelId, displayName: "Acme", username: nil, isBot: nil),
                           date: clock.now, editDate: nil, isOutgoing: false, text: "from-work", entities: [],
                           replyTo: nil, forwardFrom: nil, media: [], mediaGroupId: nil, link: nil, rawContentType: "messageText")
        _ = try await rt1.eventLog.append(Event(type: .messageNew, occurredAt: clock.now, recordedAt: clock.now, chat: chat, payload: .message(msg1)))
        _ = try await rt2.eventLog.append(Event(type: .messageNew, occurredAt: clock.now, recordedAt: clock.now, chat: chat, payload: .message(msg2)))

        let deps = Dependencies(accounts: accounts, rateLimiter: rateLimiter, clock: clock, config: config, startedAt: clock.now, logger: logger)
        let api = InProcessAPI(deps: deps, adminToken: Self.adminToken)

        let volgenic = try await FakeVolgenic(token: Self.linkToken)
        let linkClient = try GatewayLinkClient(
            baseURL: volgenic.baseURL, token: Self.linkToken, transport: URLSessionLinkTransport(),
            handler: api, accounts: accounts, version: "0.1.0", timing: Gateway.timing, logger: logger
        )
        await linkClient.start()
        defer {
            Task {
                await linkClient.stop()
                await volgenic.stop()
            }
        }

        let conn = try await volgenic.connection(0)
        let hello = try await conn.next()
        #expect(hello["type"] == "hello")
        #expect(hello["primary_account_id"] == "default")
        let helloAccounts = try #require(hello["accounts"]?.arrayValue)
        #expect(helloAccounts.count == 2)
        #expect(helloAccounts.contains { $0["account_id"] == "default" && $0["is_primary"] == true })
        #expect(helloAccounts.contains { $0["account_id"] == .string(id2) && $0["label"] == "Work" })

        // Request frame against /v1/accounts/:id/admin/status succeeds over link.
        try await conn.send(["type": "request", "id": "req-1", "method": "GET", "path": .string("/v1/accounts/\(id2)/admin/status")])
        let resp = try await conn.next()
        #expect(resp["type"] == "response" && resp["id"] == "req-1" && resp["status"] == 200)
        #expect(resp["body"]?["account_id"] == .string(id2))

        // Concurrent subscribe to BOTH accounts with independent cursors.
        try await conn.send(["type": "subscribe", "account_id": "default", "since": 0])
        try await conn.send(["type": "subscribe", "account_id": .string(id2), "since": 0])
        var seen: [String: String] = [:]
        for _ in 0..<2 {
            let frame = try await conn.next()
            #expect(frame["type"] == "event")
            if let accId = frame["account_id"]?.stringValue,
               let text = frame["event"]?["message"]?["text"]?.stringValue {
                seen[accId] = text
                #expect(frame["event"]?["account_id"] == .string(accId))
            }
        }
        #expect(seen["default"] == "from-default")
        #expect(seen[id2] == "from-work")

        // Delete id2 and verify auth_state "removed" frame is emitted over the link.
        try await accounts.deleteAccount(id2, force: true)
        var gotRemoved = false
        for _ in 0..<5 {
            let frame = try await conn.next()
            if frame["type"] == "auth_state", frame["account_id"] == .string(id2), frame["auth_state"] == "removed" {
                gotRemoved = true
                break
            }
        }
        #expect(gotRemoved)
    }
}
