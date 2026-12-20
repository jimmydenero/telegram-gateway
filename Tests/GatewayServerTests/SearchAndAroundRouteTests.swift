import Foundation
import GatewayCore
import GatewayLink
import GatewayServer
import GatewayTestSupport
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import TDLibClient
import Testing

@Suite struct SearchAndAroundRouteTests {
    @Test func globalSearchEnforcesVisibilityRecordsMediaAndIncludesChatTitle() async throws {
        let app = try await App()
        try await app.monitorDefaults() // monitors Fixtures.channelId and Fixtures.groupId, NOT Fixtures.privateChatId

        // Add Ada's profile photo so sender photo recording is also exercised.
        await app.tdlib.add(user: Fixtures.user(id: Fixtures.adaId, first: "Ada", last: "Lovelace", username: "ada", photoUniqueId: "AQADadaphoto"))

        let channelPhoto = Fixtures.message(
            chatId: Fixtures.channelId, id: 101, sender: Fixtures.chatSender(Fixtures.channelId),
            date: 1_790_000_300, content: Fixtures.photoContent(caption: "Quarterly invoice", uniqueId: "AQADinvphoto", remoteId: "remote-inv-photo")
        )
        let groupMsg = Fixtures.message(
            chatId: Fixtures.groupId, id: 202, sender: Fixtures.userSender(Fixtures.adaId),
            date: 1_790_000_200, content: Fixtures.textContent("Did you see the invoice?")
        )
        let unmonitoredMsg = Fixtures.message(
            chatId: Fixtures.privateChatId, id: 303, sender: Fixtures.userSender(Fixtures.adaId),
            date: 1_790_000_400, content: Fixtures.photoContent(caption: "Secret personal invoice", uniqueId: "AQADsecretphoto", remoteId: "remote-secret-photo")
        )
        await app.tdlib.add(message: channelPhoto)
        await app.tdlib.add(message: groupMsg)
        await app.tdlib.add(message: unmonitoredMsg)

        // App token granted ONLY channelId with history:read
        let (_, channelOnlyToken) = try await app.makeGrant(scopes: [.historyRead], chats: .list([Fixtures.channelId]))
        // App token with chats:read (and messages:read) but lacking history:read must be refused
        let (_, chatsReadOnlyToken) = try await app.makeGrant(scopes: [.chatsRead, .messagesRead], chats: .list([Fixtures.channelId]))

        try await app.application.test(.router) { client in
            // Scope and validation checks
            #expect(try await client.call(.get, "/v1/messages/search?q=invoice").status == 401)
            let forbidden = try await client.call(.get, "/v1/messages/search?q=invoice", token: chatsReadOnlyToken)
            #expect(forbidden.status == 403 && forbidden.code == "insufficient_scope" && forbidden.json["error"]?["details"]?["required"] == "history:read")
            let blankQ = try await client.call(.get, "/v1/messages/search?q=%20%20", token: App.adminToken)
            #expect(blankQ.status == 400 && blankQ.json["error"]?["details"]?["field"] == "q")
            let missingQ = try await client.call(.get, "/v1/messages/search", token: App.adminToken)
            #expect(missingQ.status == 400 && missingQ.json["error"]?["details"]?["field"] == "q")
            let badLimit = try await client.call(.get, "/v1/messages/search?q=invoice&limit=abc", token: App.adminToken)
            #expect(badLimit.status == 400 && badLimit.json["error"]?["details"]?["field"] == "limit")

            // App token sees ONLY channelId (neither groupId nor unmonitored privateChatId)
            let appRes = try await client.call(.get, "/v1/messages/search?q=invoice&limit=25", token: channelOnlyToken)
            #expect(appRes.status == 200)
            let appMsgs = try #require(appRes.json["messages"]?.arrayValue)
            #expect(appMsgs.count == 1)
            #expect(appMsgs[0]["id"] == "101")
            #expect(appMsgs[0]["chat_id"] == .id(Fixtures.channelId))
            #expect(appMsgs[0]["chat_title"] == "Acme Product Updates")
            #expect(appMsgs[0]["text"] == "Quarterly invoice")
            #expect(appRes.json["has_more"] == false && appRes.json["next_cursor"] == .null)

            // Unmonitored chat's media was NEVER recorded in store
            let secretMediaId = Identifiers.mediaId(uniqueId: "AQADsecretphoto")
            #expect(try await app.store.media(secretMediaId) == nil)
            // Allowed hit's photo WAS recorded in store
            let allowedMediaId = Identifiers.mediaId(uniqueId: "AQADinvphoto")
            #expect(try await app.store.media(allowedMediaId) != nil)

            // Admin sees both monitored chats (channelId and groupId), still NOT unmonitored privateChatId
            let adminRes = try await client.call(.get, "/v1/messages/search?q=invoice&limit=25", token: App.adminToken)
            #expect(adminRes.status == 200)
            let adminMsgs = try #require(adminRes.json["messages"]?.arrayValue)
            #expect(adminMsgs.map { $0["id"] } == ["101", "202"])
            #expect(adminMsgs.map { $0["chat_title"] } == ["Acme Product Updates", "Acme Community"])
            // Sender profile photo from groupId hit was recorded in store
            let adaPhotoId = Identifiers.mediaId(uniqueId: "AQADadaphoto")
            #expect(try await app.store.media(adaPhotoId) != nil)
            // Still never recorded unmonitored secret photo
            #expect(try await app.store.media(secretMediaId) == nil)
        }
    }

    @Test func perChatSearchAuthPaginationAndValidation() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        for id in [11, 22, 33] as [Int64] {
            await app.tdlib.add(message: Fixtures.message(
                chatId: Fixtures.channelId, id: id, sender: Fixtures.chatSender(Fixtures.channelId),
                date: 1_790_000_000 + Int(id), content: Fixtures.textContent("deploy v\(id)")
            ))
        }
        let (_, channelOnly) = try await app.makeGrant(scopes: [.historyRead], chats: .list([Fixtures.channelId]))

        try await app.application.test(.router) { client in
            // Ungranted chat returns 403 chat_not_granted
            let ungranted = try await client.call(.get, "/v1/messages/search?q=deploy&chat_id=\(Fixtures.groupId)", token: channelOnly)
            #expect(ungranted.status == 403 && ungranted.code == "chat_not_granted")
            // Unmonitored chat returns 403 even for admin
            let unmonitored = try await client.call(.get, "/v1/messages/search?q=deploy&chat_id=\(Fixtures.privateChatId)", token: App.adminToken)
            #expect(unmonitored.status == 403 && unmonitored.code == "chat_not_granted")
            // Malformed cursor returns 400
            let badCursor = try await client.call(.get, "/v1/messages/search?q=deploy&chat_id=\(Fixtures.channelId)&cursor=bad", token: channelOnly)
            #expect(badCursor.status == 400 && badCursor.json["error"]?["details"]?["field"] == "cursor")

            // Page 1 (limit=2)
            let p1 = try await client.call(.get, "/v1/messages/search?q=deploy&chat_id=\(Fixtures.channelId)&limit=2", token: channelOnly)
            #expect(p1.status == 200)
            #expect(p1.json["messages"]?.arrayValue?.map { $0["id"] } == ["33", "22"])
            #expect(p1.json["total_count"] == 3 && p1.json["has_more"] == true)
            let cursor = try #require(p1.json["next_cursor"]?.stringValue)

            // Page 2
            let p2 = try await client.call(.get, "/v1/messages/search?q=deploy&chat_id=\(Fixtures.channelId)&limit=2&cursor=\(cursor)", token: channelOnly)
            #expect(p2.status == 200)
            #expect(p2.json["messages"]?.arrayValue?.map { $0["id"] } == ["11"])
            #expect(p2.json["has_more"] == false && p2.json["next_cursor"] == .null)
        }
    }

    @Test func searchRateLimitAndFloodWaitMapping() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        let (_, token) = try await app.makeGrant(scopes: [.historyRead], chats: .list([Fixtures.channelId]))

        try await app.application.test(.router) { client in
            // Dedicated search rate-limit bucket (30/min)
            for _ in 0..<30 {
                let ok = try await client.call(.get, "/v1/messages/search?q=ping", token: token)
                #expect(ok.status == 200)
            }
            let limited = try await client.call(.get, "/v1/messages/search?q=ping", token: token)
            #expect(limited.status == 429 && limited.code == "rate_limited")
            #expect(limited.headers[.retryAfter] != nil)
            app.clock.advance(by: .seconds(60))

            // TDLib 429 flood wait maps to HTTP 429 with Retry-After
            await app.tdlib.on("searchMessages") { _ in
                throw TDLibError(code: 429, message: "Too Many Requests: retry after 23")
            }
            let flood = try await client.call(.get, "/v1/messages/search?q=ping", token: token)
            #expect(flood.status == 429 && flood.code == "rate_limited")
            #expect(flood.headers[.retryAfter] == "23")
            #expect(flood.json["error"]?["details"]?["retry_after"] == 23)
        }
    }

    @Test func historyAroundValidationContextFloodWaitAndBackwardCompatibility() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        for id in 1...10 as ClosedRange<Int64> {
            let content = id == 5
                ? Fixtures.photoContent(caption: "msg 5", uniqueId: "AQADaround5", remoteId: "remote-around-5")
                : Fixtures.textContent("msg \(id)")
            await app.tdlib.add(message: Fixtures.message(
                chatId: Fixtures.channelId, id: id, sender: Fixtures.chatSender(Fixtures.channelId),
                date: 1_790_000_000 + Int(id), content: content
            ))
        }
        let (_, historyToken) = try await app.makeGrant(scopes: [.historyRead], chats: .list([Fixtures.channelId]))
        let path = "/v1/chats/\(Fixtures.channelId)/messages"

        try await app.application.test(.router) { client in
            // Mutual exclusivity with `before` and invalid `around`
            let both = try await client.call(.get, "\(path)?before=5&around=5", token: historyToken)
            #expect(both.status == 400 && both.code == "invalid_request" && both.json["error"]?["details"]?["field"] == "around")
            let zero = try await client.call(.get, "\(path)?around=0", token: historyToken)
            #expect(zero.status == 400 && zero.json["error"]?["details"]?["field"] == "around")
            let bad = try await client.call(.get, "\(path)?around=abc", token: historyToken)
            #expect(bad.status == 400 && bad.json["error"]?["details"]?["field"] == "around")

            // Around context returns newest-first with has_older and has_newer, and records media
            let around = try await client.call(.get, "\(path)?around=5&limit=5", token: historyToken)
            #expect(around.status == 200)
            #expect(around.json["messages"]?.arrayValue?.map { $0["id"] } == ["7", "6", "5", "4", "3"])
            #expect(around.json["has_older"] == true && around.json["has_newer"] == true)
            #expect(around.json["has_more"] == true && around.json["next_before"] == "3")
            #expect(try await app.store.media(Identifiers.mediaId(uniqueId: "AQADaround5")) != nil)

            // Limit clamping works on `around`
            let clamped = try await client.call(.get, "\(path)?around=5&limit=500", token: historyToken)
            #expect(clamped.status == 200)
            #expect(clamped.json["messages"]?.arrayValue?.count == 10)
            #expect(clamped.json["has_older"] == false && clamped.json["has_newer"] == false)

            // Backward compatibility: `before`-only preserves exact keys without has_older/has_newer
            let legacy = try await client.call(.get, "\(path)?before=6&limit=3", token: historyToken)
            #expect(legacy.status == 200)
            #expect(legacy.json["messages"]?.arrayValue?.map { $0["id"] } == ["5", "4", "3"])
            #expect(legacy.json["has_more"] == true && legacy.json["next_before"] == "3")
            #expect(legacy.json.objectValue?["has_older"] == nil && legacy.json.objectValue?["has_newer"] == nil)

            // TDLib 429 flood wait maps cleanly to HTTP 429 in both `before` and `around` modes
            await app.tdlib.on("getChatHistory") { _ in
                throw TDLibError(code: 429, message: "Too Many Requests: retry after 12")
            }
            let floodAround = try await client.call(.get, "\(path)?around=5&limit=5", token: historyToken)
            #expect(floodAround.status == 429 && floodAround.code == "rate_limited" && floodAround.headers[.retryAfter] == "12")
            let floodBefore = try await client.call(.get, "\(path)?before=5&limit=5", token: historyToken)
            #expect(floodBefore.status == 429 && floodBefore.code == "rate_limited" && floodBefore.headers[.retryAfter] == "12")
        }
        #expect(await app.tdlib.requests(ofType: "openChat").isEmpty)
        #expect(await app.tdlib.requests(ofType: "viewMessages").isEmpty)
    }

    @Test func historyAndStoredEventsReportProtectionAtEachRead() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        let chat = Fixtures.channelId
        let original = Fixtures.message(chatId: chat, id: 412, sender: Fixtures.chatSender(chat),
                                        content: Fixtures.textContent("original"), canBeSaved: true)
        let edited = Fixtures.message(chatId: chat, id: 412, sender: Fixtures.chatSender(chat), editDate: 1_790_000_005,
                                      content: Fixtures.textContent("edited"), canBeSaved: false)
        await app.deps.monitor.handle(update: Fixtures.updateNewMessage(original))
        await app.tdlib.add(message: edited)
        await app.deps.monitor.handle(update: Fixtures.updateMessageContent(chatId: chat, id: 412, content: Fixtures.textContent("edited")))
        let (_, token) = try await app.makeGrant(scopes: [.historyRead, .messagesRead])
        try await app.application.test(.router) { client in
            let history = try await client.call(.get, "/v1/chats/\(chat)/messages", token: token)
            #expect(history.json["messages"]?[0]?["protected_content"] == true)
            let page = try await client.call(.get, "/v1/events?since=0", token: token)
            let events = try #require(page.json["events"]?.arrayValue)
            #expect(events.map { $0["type"] } == ["message.new", "message.edited"])
            #expect(events.map { $0["message"]?["protected_content"] } == [false, true])
        }
    }

    @Test func searchAndAroundWorkOverOutboundLink() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await app.tdlib.add(message: Fixtures.message(
            chatId: Fixtures.channelId, id: 77, sender: Fixtures.chatSender(Fixtures.channelId),
            date: 1_790_000_500, content: Fixtures.textContent("link search target")
        ))
        let api = InProcessAPI(deps: app.deps, adminToken: App.adminToken)

        let search = await api.perform(
            LinkHTTPRequest(method: "GET", path: "/v1/messages/search", query: [("q", "target"), ("limit", "10")]),
            maxBodyBytes: LinkPolicy.maxBodyBytes
        )
        #expect(search.status == 200)
        let searchJSON = try JSONValue.parse(search.body)
        #expect(searchJSON["messages"]?[0]?["id"] == "77")
        #expect(searchJSON["messages"]?[0]?["chat_title"] == "Acme Product Updates")

        let around = await api.perform(
            LinkHTTPRequest(method: "GET", path: "/v1/chats/\(Fixtures.channelId)/messages", query: [("around", "77"), ("limit", "5")]),
            maxBodyBytes: LinkPolicy.maxBodyBytes
        )
        #expect(around.status == 200)
        let aroundJSON = try JSONValue.parse(around.body)
        #expect(aroundJSON["messages"]?[0]?["id"] == "77")
        #expect(aroundJSON["has_older"] == false && aroundJSON["has_newer"] == false)
    }

    @Test func gatewayClientAndTGWSearchCLIEndToEnd() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await app.tdlib.add(message: Fixtures.message(
            chatId: Fixtures.channelId, id: 101, sender: Fixtures.chatSender(Fixtures.channelId),
            date: 1_790_000_200, content: Fixtures.textContent("invoice alpha")
        ))
        await app.tdlib.add(message: Fixtures.message(
            chatId: Fixtures.channelId, id: 102, sender: Fixtures.chatSender(Fixtures.channelId),
            date: 1_790_000_300, content: Fixtures.textContent("invoice beta"), canBeSaved: true
        ))
        await app.tdlib.add(message: Fixtures.message(
            chatId: Fixtures.privateChatId, id: 103, sender: Fixtures.userSender(Fixtures.adaId),
            date: 1_790_000_400, content: Fixtures.textContent("invoice hidden")
        ))

        let (startedStream, startedContinuation) = AsyncStream.makeStream(of: Int.self)
        var logger = Logger(label: "search-cli-test")
        logger.logLevel = .critical
        let liveApp = Application(
            router: GatewayServer.buildRouter(deps: app.deps),
            configuration: .init(address: .hostname("127.0.0.1", port: 0)),
            onServerRunning: { channel in startedContinuation.yield(channel.localAddress?.port ?? 0) },
            logger: logger
        )
        let serverTask = Task { try await liveApp.runService() }
        defer { serverTask.cancel() }

        var iterator = startedStream.makeAsyncIterator()
        let port = try #require(await iterator.next())
        #expect(port > 0)

        let gw = GatewayClient(port: port, token: App.adminToken)
        let reply = try await gw.searchMessages(query: "invoice", chatId: String(Fixtures.channelId), limit: 1)
        #expect(reply.isSuccess)
        #expect(reply.json["messages"]?.arrayValue?.map { $0["id"] } == ["102"])
        #expect(reply.json["has_more"] == true)
        let cursor = try #require(reply.json["next_cursor"]?.stringValue)

        let page2 = try await gw.searchMessages(query: "invoice", chatId: String(Fixtures.channelId), limit: 1, cursor: cursor)
        #expect(page2.isSuccess)
        #expect(page2.json["messages"]?.arrayValue?.map { $0["id"] } == ["101"])
        #expect(page2.json["has_more"] == false)

        // Exercise the built `tgw search` CLI binary against this live server if present alongside the test bundle.
        let tgwURL = Self.builtTGWBinary()
        if let tgwURL {
            let home = FileManager.default.temporaryDirectory.appending(path: "tgw-search-cli-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            let paths = Paths(home: home)
            try paths.prepare()
            try Data(#"{"port":\#(port),"secrets":"file"}"#.utf8).write(to: paths.config)
            let secretStore = FileSecretStore(path: paths.secrets)
            try secretStore.write(Secrets.adminTokenAccount, Data(App.adminToken.utf8))

            // Global search with --json
            let globalOut = try Self.runTGW(tgwURL, args: ["search", "invoice", "--json"], home: home)
            #expect(globalOut.status == 0)
            let globalJSON = try JSONValue.parse(globalOut.stdout)
            #expect(globalJSON["messages"]?.arrayValue?.map { $0["id"] } == ["102", "101"])
            #expect(globalJSON["messages"]?.arrayValue?.map { $0["protected_content"] } == [false, true])

            // Per-chat search with negative --chat id, --limit, --cursor, --json
            let chatOut = try Self.runTGW(tgwURL, args: ["search", "invoice", "--chat", String(Fixtures.channelId), "--limit", "1", "--cursor", cursor, "--json"], home: home)
            #expect(chatOut.status == 0)
            let chatJSON = try JSONValue.parse(chatOut.stdout)
            #expect(chatJSON["messages"]?.arrayValue?.map { $0["id"] } == ["101"])

            // Human-readable output includes chat title and summary line
            let textOut = try Self.runTGW(tgwURL, args: ["search", "invoice", "--limit", "5"], home: home)
            #expect(textOut.status == 0)
            #expect(textOut.stdout.contains("Acme Product Updates"))
            #expect(textOut.stdout.contains("msg=102 protected_content=false"))
            #expect(textOut.stdout.contains("msg=101 protected_content=true"))
            #expect(textOut.stdout.contains("count=2"))

            // Blank query rejected by CLI validation
            let blankOut = try Self.runTGW(tgwURL, args: ["search", "   "], home: home)
            #expect(blankOut.status != 0)
        }
    }

    private static func builtTGWBinary() -> URL? {
        let candidates: [URL] = [
            URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent().appending(path: "tgw"),
            URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: ".build/debug/tgw"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func runTGW(_ binary: URL, args: [String], home: URL) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = binary
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["TGW_HOME"] = home.path
        process.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, stdout, stderr)
    }
}
