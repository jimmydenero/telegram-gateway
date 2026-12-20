import Foundation
import Synchronization
@testable import GatewayCore
import GatewayTestSupport
import TDLibClient
import Testing

@Suite struct DeletionTests {
    let chat = Fixtures.privateChatId
    let clear: JSONObjectValue = ["operation": "clearHistory", "scope": "self"]
    let batch: JSONObjectValue = ["operation": "deleteMessages", "message_ids": ["13", "11"], "scope": "self"]

    func setup() async throws -> (Core, DeletionService) {
        let core = try await Core()
        await DeletionFixtures.install(core.tdlib)
        try await core.monitor.setMonitoredSet(MonitoredSet(chatIds: [chat]))
        return (core, deletionService(core, monitor: core.monitor, client: core.tdlib))
    }

    private func deletionService(_ core: Core, monitor: Monitor, client: any TDLibRequesting) -> DeletionService {
        let sender = MessageSender(grants: core.grants, translator: core.translator,
            telegram: FakeTelegram(tdlib: client), rateLimiter: RateLimiter(clock: core.clock), clock: core.clock)
        return DeletionService(account: "default", sender: sender, monitor: monitor)
    }

    func confirmed(_ service: DeletionService, _ body: JSONObjectValue, as principal: Principal = .admin) async throws -> JSONObjectValue {
        let preview = try await service.getDeletionOptions(body, chat: chat, as: principal)
        var request = body
        request["confirmation"] = .string(try #require(preview["confirmation"]?.stringValue))
        return request
    }

    // protects: even permissive provider flags cannot turn a group clear into removal or moderation
    @Test(arguments: [ChatType.basicGroup, .supergroup, .channel])
    func groupLimits(_ type: ChatType) throws {
        let rights = try DeletionRights(["can_be_deleted_only_for_self": true, "can_be_deleted_for_all_users": true])
        let snapshot = DeletionSnapshot(user: 1, type: type, last: 5, lastEdit: 0, revision: 0, rights: rights, items: [])
        for scope in ["self", "both"] {
            let deletion = try DeletionTarget(["operation": "deleteChat", "scope": .string(scope)], chat: -10)
            #expect(!snapshot.permits(deletion))
        }
        let both = try DeletionTarget(["operation": "clearHistory", "scope": "both"], chat: -10)
        #expect(!snapshot.permits(both))
    }

    // protects: a mixed selection requires both directions and bulk authority, and never silently drops an ineligible ID
    @Test func batchRights() async throws {
        let (core, service) = try await setup()
        let (grant, _) = try await core.makeGrant(scopes: [.historyRead, .messagesSend, .chatsManage], chats: .list([chat]))
        let denied = try await service.getDeletionOptions(batch, chat: chat, as: .app(grant))
        let missing = try #require(denied["missing_scopes"]?.arrayValue)
        #expect(missing.count == 3)
        #expect(Set(missing) == ["messages:delete_incoming", "messages:delete_multiple", "messages:delete_outgoing"])
        #expect(denied["confirmation"] == nil)
        var both = batch
        both["scope"] = "both"
        let preview = try await service.getDeletionOptions(both, chat: chat, as: .admin)
        #expect(preview["allowed"] == false && preview["confirmation"] == nil)
        let messages = try #require(preview["messages"]?.arrayValue)
        #expect(messages.count == 2)
        #expect(messages.first { $0["id"] == "11" }?["rights"]?["both"] == true)
        #expect(messages.first { $0["id"] == "13" }?["rights"]?["both"] == false)
        #expect(await core.tdlib.requests(ofType: "deleteMessages").isEmpty)
    }

    // protects: a provider permission lost after preview cannot erase even the still-eligible portion
    @Test func changedMessageRight() async throws {
        let (core, service) = try await setup()
        let request = try await confirmed(service, batch)
        await core.tdlib.on("getMessageProperties") { fields in
            ["@type": "messageProperties", "can_be_deleted_only_for_self": fields.int64("message_id") != MessageId.toInternal(13),
             "can_be_deleted_for_all_users": true]
        }
        _ = await apiError { try await service.deleteMessages(request, chat: chat, as: .admin) }
        #expect(await core.tdlib.requests(ofType: "deleteMessages").isEmpty)
    }

    // protects: a reused slot and a shared peer cannot transfer deletion authority to another login
    @Test func freshPreviewAfterLoginChange() async throws {
        let (core, service) = try await setup()
        let (_, token) = try await core.makeGrant(scopes: [.historyRead, .historyClear], chats: .list([chat]))
        await core.tdlib.setMe(userId: 999, displayName: "Another")
        let principal = try await core.grants.authenticate(bearer: token)
        let error = await apiError { try await service.getDeletionOptions(clear, chat: chat, as: principal) }
        #expect(error?.code == "deletion_grant_mismatch")
        #expect(await core.tdlib.requests(ofType: "deleteChatHistory").isEmpty)
        let (newGrant, _) = try await core.makeGrant(scopes: [.historyRead, .historyClear], chats: .list([chat]))
        _ = try await confirmed(service, clear, as: .app(newGrant))
    }

    // protects: two logins sharing a peer and message IDs each publish their own removal once
    @Test(arguments: [false, true])
    func successiveLoginsPublishRemoval(_ loginDuringWrite: Bool) async throws {
        let (core, _) = try await setup()
        let log = InterleavingDeletionLog(core.eventLog)
        let monitor = Monitor(store: core.store, eventLog: log, translator: core.translator, tdlib: core.tdlib, clock: core.clock)
        try await monitor.load()
        let service = deletionService(core, monitor: monitor, client: core.tdlib)
        let scope: [Scope] = [.historyRead, .deleteOutgoing]
        let selection: JSONObjectValue = ["operation": "deleteMessages", "message_ids": ["13"], "scope": "self"]
        let update = Fixtures.updateDeleteMessages(chatId: chat, ids: [13], permanent: true, fromCache: false)
        let ready = JSONBox(["@type": "updateAuthorizationState", "authorization_state": ["@type": "authorizationStateReady"]])
        let logout = JSONBox(["@type": "updateAuthorizationState", "authorization_state": ["@type": "authorizationStateLoggingOut"]])
        await monitor.handle(update: ready)
        let (first, _) = try await core.makeGrant(scopes: scope, chats: .list([chat]))
        let firstRequest = try await confirmed(service, selection, as: .app(first))
        let switchLogin: @Sendable () async -> Void = { [tdlib = core.tdlib] in
            await monitor.handle(update: logout)
            await DeletionFixtures.install(tdlib)
            await tdlib.setMe(userId: 999, displayName: "Another")
            await monitor.handle(update: ready)
        }
        if loginDuringWrite { await log.beforeReturning(switchLogin) }
        let firstResult = try await service.deleteMessages(firstRequest, chat: chat, as: .app(first))
        if loginDuringWrite {
            #expect(firstResult["outcome"] == "partial")
        } else {
            #expect(firstResult["outcome"] == "acknowledged")
            await monitor.handle(update: update)
            await switchLogin()
        }
        let (second, _) = try await core.makeGrant(scopes: scope, chats: .list([chat]))
        let secondRequest = try await confirmed(service, selection, as: .app(second))
        let secondResult = try await service.deleteMessages(secondRequest, chat: chat, as: .app(second))
        #expect(secondResult["outcome"] == "acknowledged")
        await monitor.handle(update: update)
        let events = try await core.store.events(since: 0, limit: 10, types: [.messageDeleted], chatIds: [chat])
        #expect(events.map { $0.json()["message_ids"] } == [.array(["13"]), .array(["13"])])
    }

    // protects: stale, expired or cross-login confirmations never wipe newer or unrelated history
    @Test(arguments: ["latest", "intervening", "expired", "login", "revoked", "scope", "unsupported"])
    func invalidated(_ reason: String) async throws {
        let (core, service) = try await setup()
        let (grant, _) = try await core.makeGrant(scopes: [.historyRead, .historyClear, .deleteBoth], chats: .list([chat]))
        var request = try await confirmed(service, clear, as: .app(grant))
        switch reason {
        case "latest": await core.tdlib.add(chat: DeletionFixtures.chat(last: 15))
        case "intervening": await core.monitor.handle(update: Fixtures.updateDeleteMessages(chatId: chat, ids: [10], permanent: true, fromCache: false))
        case "expired": core.clock.advance(by: .seconds(120))
        case "login": await core.tdlib.setMe(userId: 999, displayName: "Another")
        case "revoked": try await core.grants.revoke(grant.id)
        case "scope": request["scope"] = "both"
        default: await core.tdlib.add(chat: Fixtures.privateChat(userId: chat, title: "Old client"))
        }
        let error = await apiError { try await service.clearHistory(request, chat: chat, as: .app(grant)) }
        if reason == "unsupported" { #expect(error?.code == "deletion_unsupported") }
        #expect(await core.tdlib.requests(ofType: "deleteChatHistory").isEmpty)
    }

    // protects: refusal and uncertain results leave local history untouched and cannot be replayed
    @Test(arguments: [false, true])
    func failedAcknowledgement(_ refused: Bool) async throws {
        let (core, service) = try await setup()
        let request = try await confirmed(service, clear)
        let head = try await core.eventLog.headSeq()
        await core.tdlib.on("deleteChatHistory") { _ in
            if refused { throw TDLibError(code: 400, message: "denied") }
            return ["@type": "unexpected"]
        }
        let error = await apiError { try await service.clearHistory(request, chat: chat, as: .admin) }
        #expect(error?.code == (refused ? "deletion_refused" : "deletion_unknown"))
        _ = await apiError { try await service.clearHistory(request, chat: chat, as: .admin) }
        #expect(await core.tdlib.requests(ofType: "deleteChatHistory").count == 1)
        #expect(try await core.eventLog.headSeq() == head)
        #expect(try await core.store.chat(chat)?.state?.unreadCount == 1)
    }

    // protects: a dropped local send must not remove a real message or silence its subsequent updates
    @Test func mixedLocalAndServerRemovals() async throws {
        let (core, _) = try await setup()
        let reaction = Fixtures.updateMessageInteractionInfo(chatId: chat, id: 14,
            info: Fixtures.interactionInfo(reactions: [("👍", nil, 1, false)]))
        await core.monitor.handle(update: reaction)
        let since = try await core.eventLog.headSeq()
        let local = MessageId.toInternal(14) + 1
        await core.monitor.handle(update: JSONBox([
            "@type": "updateDeleteMessages", "chat_id": chat, "is_permanent": true, "from_cache": false,
            "message_ids": [local, MessageId.toInternal(13), 0, MessageId.toInternal(-1)],
        ]))
        // The unchanged reaction must still be cached, and the edit must still reach subscribers.
        await core.monitor.handle(update: reaction)
        await core.monitor.handle(update: Fixtures.updateMessageEdited(chatId: chat, id: 14, editDate: 1_790_000_001))
        let events = try await core.store.events(since: since, limit: 10,
            types: [.messageDeleted, .messageReactions, .messageEdited], chatIds: [chat])
        #expect(events.map(\.type) == [.messageDeleted, .messageEdited])
        #expect(events.first?.json()["message_ids"] == ["13"])
        #expect(events.last?.messageId == 14)
    }

    // protects: self-only deletion and the event invalidate exactly the selected IDs once, preserving neighboring history
    @Test func selectedOnly() async throws {
        let (core, service) = try await setup()
        let request = try await confirmed(service, batch)
        let result = try await service.deleteMessages(request, chat: chat, as: .admin)
        #expect(result["outcome"] == "acknowledged")
        let sent = try #require(await core.tdlib.requests(ofType: "deleteMessages").first)
        #expect(sent.object.bool("revoke") == false)
        let selected = try #require(sent.object["message_ids"] as? [Int64])
        #expect(selected.count == 2)
        #expect(Set(selected) == Set([11, 13].map(MessageId.toInternal)))
        await core.monitor.handle(update: Fixtures.updateDeleteMessages(chatId: chat, ids: [11, 13], permanent: true, fromCache: false))
        let events = try await core.store.events(since: 0, limit: 10, types: [.messageDeleted, .historyCleared], chatIds: nil)
        #expect(events.count == 1)
        let removed = try #require(events.first?.json()["message_ids"]?.arrayValue)
        #expect(removed.count == 2)
        #expect(Set(removed) == ["11", "13"])
        let history = try await core.tdlib.request("getChatHistory", ["chat_id": chat, "limit": 10])
        let remaining = try #require(history.object.array("messages")).compactMap { ($0 as? JSONObject)?.int64("id") }
        #expect(remaining.count == 2)
        #expect(Set(remaining) == Set([12, 14].map(MessageId.toInternal)))
        let forbidden = ["deleteChatHistory", "deleteChat", "leaveChat", "sendMessage", "openChat", "viewMessages", "readAllChatMentions", "sendChatAction"]
        #expect(await core.tdlib.requests.allSatisfy { !forbidden.contains($0.object.type ?? "") })
    }

    // protects: a page fetched before deletion cannot restore removed content or skip its surviving neighbors
    @Test(arguments: [false, true])
    func delayedBackfill(_ wholeHistory: Bool) async throws {
        let (core, _) = try await setup()
        try await core.store.deleteCursor(chatId: chat)
        try await core.store.advanceCursor(chatId: chat, messageId: MessageId.toInternal(10), now: core.clock.now)
        let client = InterleavingClient(core.tdlib)
        let monitor = Monitor(store: core.store, eventLog: core.eventLog, translator: Translator(tdlib: client),
                              tdlib: client, clock: core.clock)
        try await monitor.load()
        let service = deletionService(core, monitor: monitor, client: client)
        let request = try await confirmed(service, wholeHistory ? clear : batch)
        await client.beforeReturning("getChatHistory") {
            let result = wholeHistory
                ? try await service.clearHistory(request, chat: chat, as: .admin)
                : try await service.deleteMessages(request, chat: chat, as: .admin)
            #expect(result["outcome"] == "acknowledged")
        }
        await monitor.startBackfill()
        await monitor.waitForBackfill()
        let events = try await core.store.events(since: 0, limit: 10, types: [.messageDeleted, .historyCleared, .messageNew], chatIds: [chat])
        #expect(events.first?.type == (wholeHistory ? .historyCleared : .messageDeleted))
        let survivors: [Int64] = wholeHistory ? [] : [12, 14]
        #expect(events.dropFirst().compactMap(\.messageId) == survivors)
        #expect(events.count == survivors.count + 1)
    }

    // protects: delayed live content cannot resurrect removed messages or hide the surviving messages
    @Test(arguments: [false, true], [false, true])
    func delayedLiveTranslation(_ wholeHistory: Bool, _ edit: Bool) async throws {
        let (core, _) = try await setup()
        let client = InterleavingClient(core.tdlib)
        let monitor = Monitor(store: core.store, eventLog: core.eventLog, translator: Translator(tdlib: client),
                              tdlib: client, clock: core.clock)
        try await monitor.load()
        let service = deletionService(core, monitor: monitor, client: client)
        let stale = edit
            ? Fixtures.updateMessageEdited(chatId: chat, id: 13, editDate: 1_790_000_001)
            : Fixtures.updateNewMessage(Fixtures.sentMessage(chatId: chat, id: 13, text: "old content"))
        let survivor: Int64 = wholeHistory ? 15 : 12
        let neighbor = Fixtures.updateMessageEdited(chatId: chat, id: survivor, editDate: 1_790_000_002)
        await core.tdlib.add(message: Fixtures.sentMessage(chatId: chat, id: survivor, text: "keep"))
        await client.beforeReturning(edit ? "getMessage" : "getChat") {
            await client.beforeReturning("getMessage") {
                let request = try await confirmed(service, wholeHistory ? clear : batch)
                let result = wholeHistory
                    ? try await service.clearHistory(request, chat: chat, as: .admin)
                    : try await service.deleteMessages(request, chat: chat, as: .admin)
                #expect(result["outcome"] == "acknowledged")
            }
            await monitor.handle(update: neighbor)
        }
        await monitor.handle(update: stale)
        let events = try await core.store.events(since: 0, limit: 10,
            types: [.messageDeleted, .historyCleared, .messageNew, .messageEdited], chatIds: [chat])
        #expect(events.map(\.type) == [wholeHistory ? .historyCleared : .messageDeleted, .messageEdited])
        #expect(events.compactMap(\.messageId) == [survivor])
    }

    // protects: an update that failed to reach disk cannot mask the removal when Telegram acknowledges it
    @Test func updateWriteFailsBeforeAcknowledgement() async throws {
        let (core, _) = try await setup()
        let client = InterleavingClient(core.tdlib)
        let log = FailFirstDeletion(core.eventLog)
        let monitor = Monitor(store: core.store, eventLog: log, translator: core.translator, tdlib: client, clock: core.clock)
        try await monitor.load()
        let service = deletionService(core, monitor: monitor, client: client)
        let request = try await confirmed(service, batch)
        await client.beforeReturning("deleteMessages") {
            await monitor.handle(update: Fixtures.updateDeleteMessages(chatId: chat, ids: [11, 13], permanent: true, fromCache: false))
        }
        let result = try await service.deleteMessages(request, chat: chat, as: .admin)
        #expect(result["outcome"] == "acknowledged")
        let events = try await core.store.events(since: 0, limit: 10, types: [.messageDeleted], chatIds: [chat])
        #expect(events.count == 1)
        let removed = try #require(events.first?.json()["message_ids"]?.arrayValue)
        #expect(removed.count == 2 && Set(removed) == ["11", "13"])
        #expect(await core.tdlib.requests(ofType: "deleteMessages").count == 1)
    }

    // protects: removing a private conversation and clearing it submit different flags and bounded events
    @Test(arguments: [false, true], [false, true])
    func history(_ remove: Bool, _ both: Bool) async throws {
        let (core, service) = try await setup()
        let request = try await confirmed(service, ["operation": remove ? "deleteChat" : "clearHistory", "scope": both ? "both" : "self"])
        if remove { _ = try await service.deleteChat(request, chat: chat, as: .admin) }
        else { _ = try await service.clearHistory(request, chat: chat, as: .admin) }
        let sent = try #require(await core.tdlib.requests(ofType: "deleteChatHistory").first)
        #expect(sent.object.bool("remove_from_chat_list") == remove)
        #expect(sent.object.bool("revoke") == both)
        #expect(try await core.store.chat(chat)?.state?.unreadCount == 0)
        let events = try await core.store.events(since: 0, limit: 10, types: [.historyCleared], chatIds: [chat])
        #expect(events.count == 1)
        #expect(events.first?.json()["through_message_id"] == "14")
        #expect(events.first?.json()["removed_from_list"] == .bool(remove))
        #expect(try await core.store.cursor(chatId: chat) == MessageId.toInternal(14))
    }

    // protects: a delayed deletion refresh cannot hide a reopened chat or clear its new unread badge
    @Test(arguments: [false, true])
    func delayedDeletionRefresh(_ updateDuringRetry: Bool) async throws {
        let (core, _) = try await setup()
        let client = InterleavingClient(core.tdlib)
        let service = deletionService(core, monitor: core.monitor, client: client)
        let request = try await confirmed(service, ["operation": "deleteChat", "scope": "self"])
        await client.beforeReturning("deleteChatHistory") {
            // Hold the empty chat response while Telegram reopens the conversation.
            await client.beforeReturning("getChat") {
                let reopened = Fixtures.withState(DeletionFixtures.chat(last: 16), unread: 2, mentions: 1,
                    lastReadInbox: 14, positions: [Fixtures.chatPosition(order: "123")])
                await core.tdlib.add(chat: reopened)
                await core.monitor.handle(update: Fixtures.updateChatReadInbox(chatId: chat, lastRead: 14, unread: 2))
                await core.monitor.handle(update: Fixtures.updateChatPosition(chatId: chat, Fixtures.chatPosition(order: "123")))
                // Release the response outside the coalescing window so a stale
                // state would also be visible in the subscriber's event stream.
                core.clock.advance(by: .seconds(12))
                if updateDuringRetry {
                    await client.beforeReturning("getChat") {
                        await core.monitor.handle(update: Fixtures.updateChatReadInbox(chatId: chat, lastRead: 14, unread: 3))
                        await core.monitor.handle(update: Fixtures.updateChatPosition(chatId: chat, Fixtures.chatPosition(order: "124")))
                        core.clock.advance(by: .seconds(12))
                    }
                }
            }
        }
        let result = try await service.deleteChat(request, chat: chat, as: .admin)
        #expect(result["outcome"] == (updateDuringRetry ? "partial" : "acknowledged"))
        #expect(await core.tdlib.requests(ofType: "deleteChatHistory").count == 1)
        let unread = updateDuringRetry ? 3 : 2
        let order = updateDuringRetry ? "124" : "123"
        let state = try #require(try await core.store.chat(chat)?.state)
        #expect(state.unreadCount == unread && state.order == order)
        // The mention count is only available from a fresh snapshot.
        if !updateDuringRetry { #expect(state.unreadMentionCount == 1) }
        #expect(await core.translator.state(chat) == state)
        let events = try await core.store.events(since: 0, limit: 20, types: [.chatRead, .chatPosition], chatIds: [chat])
        #expect(events.last { $0.type == .chatRead }?.json()["unread_count"] == .number(Double(unread)))
        #expect(events.last { $0.type == .chatPosition }?.json()["order"] == .string(order))
    }

    // protects: a local failure after acknowledgement must not trigger a second deletion
    @Test func partialAfterAcknowledgement() async throws {
        let (core, service) = try await setup()
        let request = try await confirmed(service, clear)
        final class State: Sendable { let acknowledged = Mutex(false) }
        let state = State()
        await core.tdlib.on("deleteChatHistory") { _ in
            state.acknowledged.withLock { $0 = true }
            return ["@type": "ok"]
        }
        await core.tdlib.on("getChat") { _ in
            if state.acknowledged.withLock({ $0 }) { throw TDLibError.closed }
            return DeletionFixtures.chat().object
        }
        let response = try await service.clearHistory(request, chat: chat, as: .admin)
        #expect(response["acknowledged"] == true && response["outcome"] == "partial")
        _ = await apiError { try await service.clearHistory(request, chat: chat, as: .admin) }
        #expect(await core.tdlib.requests(ofType: "deleteChatHistory").count == 1)
    }

    // protects: approving an ordinary request cannot implicitly grant conversation removal
    @Test func explicitGrant() async throws {
        let (core, _) = try await setup()
        let request = try await core.accessRequests.create(.init(name: "Client", description: "History",
            scopes: [.historyRead, .chatsDelete], requestedChats: [chat], webhookUrl: nil))
        _ = await apiError { try await core.accessRequests.approve(request.id, .init(chats: .list([chat]))) }
        let grant = try await core.accessRequests.approve(request.id, .init(chats: .list([chat]), scopes: [.historyRead]))
        #expect(!grant.has(.chatsDelete))
    }
}

/// Hold one already computed response until the competing operation finishes.
/// No sleeps or assumptions about which task the executor runs first.
private actor InterleavingClient: TDLibRequesting {
    let fake: FakeTDLib
    private var hooks: [String: @Sendable () async throws -> Void] = [:]

    init(_ fake: FakeTDLib) { self.fake = fake }

    func beforeReturning(_ type: String, run: @escaping @Sendable () async throws -> Void) {
        hooks[type] = run
    }

    func request(_ request: JSONBox) async throws -> JSONBox {
        let response = try await fake.request(request)
        if let type = request.object.type, let hook = hooks.removeValue(forKey: type) { try await hook() }
        return response
    }
}

private actor FailFirstDeletion: EventAppending {
    let log: EventLog
    private var failed = false

    init(_ log: EventLog) { self.log = log }

    func append(_ event: Event) async throws -> Int64 {
        if event.type == .messageDeleted && !failed {
            failed = true
            throw CocoaError(.fileWriteUnknown)
        }
        return try await log.append(event)
    }
}

private actor InterleavingDeletionLog: EventAppending {
    let log: EventLog
    private var hook: (@Sendable () async -> Void)?

    init(_ log: EventLog) { self.log = log }

    func beforeReturning(_ hook: @escaping @Sendable () async -> Void) {
        self.hook = hook
    }

    func append(_ event: Event) async throws -> Int64 {
        let seq = try await log.append(event)
        if event.type == .messageDeleted, let hook {
            self.hook = nil
            await hook()
        }
        return seq
    }
}
