import Foundation
import GatewayCore
import GatewayServer
import GatewayTestSupport
import HummingbirdTesting
import TDLibClient
import Testing

@Suite struct GroupRouteTests {
    static let root = "/v1/accounts/default/groups/"
    static let creation: JSONValue = [
        "request_id": "f92dd6fc-bbab-4057-83e2-b2ad0ae5d073", "title": "Family",
        "user_ids": ["123456789", "22"], "confirm": "createGroup", "telegram_user_id": "11",
    ]

    // protects: a lost response must not create another group, hide a failed invitation or use the primary login.
    @Test func createOnceInSelectedAccount() async throws {
        let app = try await MultiAccountApp()
        defer { Task { await app.cleanup() } }
        let (_, first) = try await app.accounts.createAccount(id: "first")
        let (_, selected) = try await app.accounts.createAccount(id: "selected")
        try await app.populate("first", userId: 10)
        try await app.populate("selected", userId: 11)
        let session = try #require(app.ledger.sessions(for: "selected").last)
        let fake = try #require(await session.requesting() as? FakeTDLib)
        await fake.setMe(userId: 11, displayName: "Casey")
        await fake.on("createNewBasicGroupChat") { _ in
            ["@type": "createdBasicGroupChat", "chat_id": Fixtures.basicGroupChatId,
             "failed_to_add_members": ["@type": "failedToAddMembers", "failed_to_add_members": [
                ["@type": "failedToAddMember", "user_id": 22, "premium_would_allow_invite": true] as JSONObject,
             ]] as JSONObject]
        }
        let path = "/v1/accounts/selected/groups/"
        let token = MultiAccountApp.adminToken
        try await app.application.test(.router) { client in
            let caps = try await client.call(.get, path + "capabilities", token: token)
            #expect(caps.json["version"] == 1)
            #expect(caps.json["actions"]?.arrayValue?.contains("createGroup") == true)
            let created = try await client.call(.post, path + "createGroup", token: token, body: Self.creation)
            #expect(created.status == 201)
            #expect(created.json["account_id"] == "selected")
            #expect(created.json["chat"]?["id"] == .id(Fixtures.basicGroupChatId))
            #expect(created.json["chat"]?["is_monitored"] == true)
            #expect(created.json["invitation_outcome"] == "partial")
            #expect(created.json["members"]?[0]?["outcome"] == "added")
            #expect(created.json["members"]?[1]?["outcome"] == "failed")
            #expect(created.json["members"]?[1]?["premium_would_allow_invite"] == true)
            let replay = try await client.call(.post, path + "createGroup", token: token, body: Self.creation)
            #expect(replay.json["replayed"] == true)
            #expect(replay.json["chat_id"] == created.json["chat_id"])
            var altered = try #require(Self.creation.objectValue)
            altered["title"] = "Elsewhere"
            let conflict = try await client.call(.post, path + "createGroup", token: token, body: .object(altered))
            #expect(conflict.status == 409)
        }
        #expect(try await first.store.effectiveMonitoredChatIds().isEmpty)
        #expect(await selected.monitor.monitoredChatIds.contains(Fixtures.basicGroupChatId))
        #expect(await fake.requests(ofType: "createNewBasicGroupChat").count == 1)
    }

    // protects: an interrupted creation is not a license to retry a possibly successful Telegram write.
    @Test func uncertainCreationStaysReserved() async throws {
        let app = try await App()
        await app.tdlib.setMe(userId: 11, displayName: "Casey")
        await app.tdlib.on("createNewBasicGroupChat") { _ in throw CancellationError() }
        try await app.application.test(.router) { client in
            let path = Self.root + "createGroup"
            _ = try await client.call(.post, path, token: App.adminToken, body: Self.creation)
            let retry = try await client.call(.post, path, token: App.adminToken, body: Self.creation)
            #expect(retry.code == "group_creation_pending")
        }
        #expect(await app.tdlib.requests(ofType: "createNewBasicGroupChat").count == 1)
    }

    // protects: legacy grants, a different chat, a revoked token or stale confirmation must not change membership.
    @Test func enforceAuthorization() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await app.tdlib.setMe(userId: 11, displayName: "Casey")
        let chats = GrantChats.list([Fixtures.groupId])
        let (_, legacy) = try await app.makeGrant(scopes: [.chatsManage, .messagesSend, .chatsRead], chats: chats)
        let (_, wrong) = try await app.makeGrant(scopes: [.groupsLeave])
        let (grant, allowed) = try await app.makeGrant(scopes: [.groupsLeave], chats: chats)
        let body: JSONValue = ["chat_id": .id(Fixtures.groupId), "confirm": "leaveGroup", "telegram_user_id": "11"]
        try await app.application.test(.router) { client in
            let caps = try await client.call(.get, Self.root + "capabilities", token: legacy)
            #expect(caps.json["actions"] == [])
            let create = try await client.call(.post, Self.root + "createGroup", token: legacy, body: Self.creation)
            #expect(create.status == 403)
            let path = Self.root + "leaveGroup"
            for token in [legacy, wrong] {
                let denied = try await client.call(.post, path, token: token, body: body)
                #expect(denied.status == 403)
            }
            for input: JSONValue in [
                ["chat_id": .id(Fixtures.groupId), "telegram_user_id": "11"],
                ["chat_id": .id(Fixtures.groupId), "confirm": "leaveGroup", "telegram_user_id": "12"],
                ["chat_id": .id(Fixtures.groupId), "confirm": "leaveGroup", "telegram_user_id": "11", "delete": true],
                ["chat_id": .id(Fixtures.channelId), "confirm": "leaveGroup", "telegram_user_id": "11"],
            ] {
                let denied = try await client.call(.post, path, token: App.adminToken, body: input)
                #expect((400..<500).contains(denied.status))
            }
            try await app.deps.grants.revoke(grant.id)
            let revoked = try await client.call(.post, path, token: allowed, body: body)
            #expect(revoked.status == 401)
        }
        #expect(await app.tdlib.requests(ofType: "leaveChat").isEmpty)
        #expect(await app.tdlib.requests(ofType: "createNewBasicGroupChat").isEmpty)
    }
}

extension GroupRouteTests {
    // protects: hidden members must not appear to be a complete roster, and former members must not gain access.
    @Test func visibilityTracksMembership() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await app.tdlib.setMe(userId: 11, displayName: "Casey")
        await app.tdlib.on("getSupergroupFullInfo") { _ in ["can_get_members": true, "has_hidden_members": true] }
        await app.tdlib.on("getSupergroupMembers") { _ in ["total_count": 0, "members": [JSONObject]()] }
        let (_, token) = try await app.makeGrant(scopes: [.groupsRead, .groupsManage], chats: .list([Fixtures.groupId]))
        try await app.application.test(.router) { client in
            for active in [true, false] {
                let status: JSONObject = ["@type": "chatMemberStatusRestricted", "is_member": active,
                                          "permissions": ["can_change_info": true]]
                await app.tdlib.add(supergroup: JSONBox(["id": Fixtures.groupSupergroupId, "is_channel": false,
                                                        "status": status, "member_count": 5]))
                let result = try await client.call(.post, Self.root + "getGroup", token: token, body: ["chat_id": .id(Fixtures.groupId)])
                #expect(result.json["role"] == "restricted")
                #expect(result.json["is_member"] == .bool(active))
                #expect(result.json["members_limited"] == .bool(active))
                #expect(result.json["actions"]?.arrayValue?.contains("updateGroup") == active)
            }
        }
        #expect(await app.tdlib.requests(ofType: "getSupergroupMembers").count == 1)
    }

    // protects: a Telegram refusal must not look like a successful add, and a removal must not become a ban or a deletion.
    @Test func scopedMembershipOperations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try await App(uploadDirectory: directory)
        let chat = Fixtures.groupId
        await app.tdlib.setMe(userId: 11, displayName: "Casey")
        let status: JSONObject = ["@type": "chatMemberStatusAdministrator", "rights": [
            "can_invite_users": true, "can_change_info": true, "can_restrict_members": true, "can_promote_members": true,
        ]]
        await app.tdlib.add(supergroup: JSONBox(["@type": "supergroup", "id": Fixtures.groupSupergroupId,
                                               "is_channel": false, "status": status, "member_count": 2]))
        try await app.monitorDefaults()
        let (_, token) = try await app.makeGrant(scopes: [.groupsRead, .groupsManage, .groupsLeave], chats: .list([chat]))
        let member = JSONBox(["@type": "chatMember", "member_id": ["@type": "messageSenderUser", "user_id": Fixtures.adaId] as JSONObject,
                              "status": ["@type": "chatMemberStatusMember"]])
        await app.tdlib.on("getChatMember") { _ in member.object }
        await app.tdlib.on("getSupergroupFullInfo") { _ in ["can_get_members": true] }
        await app.tdlib.on("getSupergroupMembers") { _ in ["total_count": 2, "members": [member.object]] }
        await app.tdlib.on("addChatMember") { _ in ["failed_to_add_members": [["user_id": 22]]] }
        await app.tdlib.on("createChatInviteLink") { _ in ["invite_link": "https://example.invalid/invite"] }
        for name in ["setChatMemberStatus", "setChatTitle", "setChatPhoto", "leaveChat"] {
            await app.tdlib.on(name) { _ in ["@type": "ok"] }
        }
        try await app.application.test(.router) { client in
            let details = try await client.call(.post, Self.root + "getGroup", token: token, body: ["chat_id": .id(chat), "limit": 1])
            #expect(details.json["next_offset"] == 1)
            #expect(details.json["members"]?[0]?["can_change_role"] == true)
            #expect(details.json["members"]?[0]?["display_name"] == "Ada Lovelace")
            #expect(!details.json.serializedString().contains("@type"))
            let operations: [(String, JSONObjectValue, JSONValue)] = [
                ("updateGroup", ["title": "Team"], "updated"),
                ("updateGroup", ["photo_base64": "/9j/2Q=="], "updated"),
                ("inviteMember", ["user_id": "22"], "failed"),
                ("inviteMember", ["create_link": true], "link_created"),
                ("setMemberRole", ["user_id": .id(Fixtures.adaId), "role": "admin", "rights": ["can_change_info"]], "role_changed"),
                ("removeMember", ["user_id": .id(Fixtures.adaId)], "removed"),
                ("leaveGroup", [:], "left"),
            ]
            for (action, fields, outcome) in operations {
                var input = fields
                input["chat_id"] = .id(chat)
                input["confirm"] = .string(action)
                input["telegram_user_id"] = "11"
                let reply = try await client.call(.post, Self.root + action, token: token, body: .object(input))
                #expect(reply.json["outcome"] == outcome)
            }
        }
        let statuses = await app.tdlib.requests(ofType: "setChatMemberStatus").compactMap { $0.object.object("status") }
        #expect(statuses.first?.object("rights")?.bool("can_change_info") == true)
        #expect(statuses.first?.object("rights")?.bool("can_promote_members") != true)
        #expect(statuses.last?.type == "chatMemberStatusLeft")
        #expect(await app.tdlib.requests(ofType: "leaveChat").count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let forbidden = ["deleteChat", "deleteChatHistory", "banChatMember", "sendMessage", "openChat", "viewMessages", "sendChatAction"]
        let methods = await app.tdlib.requests.compactMap { $0.object.type }
        #expect(Set(methods).isDisjoint(with: forbidden))
        let before = try await app.deps.eventLog.headSeq()
        await app.deps.monitor.handle(update: JSONBox(["@type": "updateChatPermissions", "chat_id": chat]))
        let events = try await app.deps.eventLog.page(since: before, limit: 10)
        #expect(events.events.map(\.type) == [.groupChanged])
        #expect(!Grants.visibleEventTypes(scopes: [.chatsRead]).contains(.groupChanged))
    }
}

extension GroupRouteTests {
    private static func acceptCreation(_ fake: FakeTDLib) async {
        await fake.on("createNewBasicGroupChat") { _ in
            ["@type": "createdBasicGroupChat", "chat_id": Fixtures.basicGroupChatId,
             "failed_to_add_members": ["@type": "failedToAddMembers", "failed_to_add_members": [JSONObject]()] as JSONObject]
        }
    }

    // protects: the first incoming message must be recorded even when Telegram cannot yet return the created chat.
    @Test func monitorBeforeEnrichment() async throws {
        let app = try await App()
        await app.tdlib.setMe(userId: 11, displayName: "Casey")
        await Self.acceptCreation(app.tdlib)
        await app.tdlib.on("getChat") { _ in throw TDLibError(code: 404, message: "Not available yet") }
        try await app.application.test(.router) { client in
            let reply = try await client.call(.post, Self.root + "createGroup", token: App.adminToken, body: Self.creation)
            #expect(reply.json["refresh_pending"] == true)
            #expect(reply.json["chat"]?["is_monitored"] == true)
        }
        let chat = Fixtures.basicGroupChatId
        #expect(await app.deps.monitor.monitoredChatIds == [chat])
        #expect(try await app.store.chat(chat)?.title == "Family")
        let message = Fixtures.message(chatId: chat, id: 42, sender: Fixtures.userSender(Fixtures.adaId),
                                       content: Fixtures.textContent("Hello"))
        await app.deps.monitor.handle(update: Fixtures.updateNewMessage(message))
        let page = try await app.deps.eventLog.page(since: 0, limit: 10)
        #expect(page.events.map(\.type) == [.monitoringStarted, .messageNew])
        #expect(page.events.last?.messageId == 42)
        #expect(page.events.last?.chatId == chat)
    }

    // protects: a definitive flood wait must allow one later creation without losing the original UUID binding.
    @Test func retryAfterFloodWait() async throws {
        let app = try await App()
        await app.tdlib.setMe(userId: 11, displayName: "Casey")
        await app.tdlib.on("createNewBasicGroupChat") { _ in throw TDLibError(code: 429, message: "FLOOD_WAIT_7") }
        try await app.application.test(.router) { client in
            let path = Self.root + "createGroup"
            let first = try await client.call(.post, path, token: App.adminToken, body: Self.creation)
            #expect(first.status == 429)
            await Self.acceptCreation(app.tdlib)
            var changed = try #require(Self.creation.objectValue)
            changed["title"] = "Wrong group"
            let conflict = try await client.call(.post, path, token: App.adminToken, body: .object(changed))
            #expect(conflict.code == "group_request_conflict")
            let early = try await client.call(.post, path, token: App.adminToken, body: Self.creation)
            #expect(early.status == 429)
            #expect(await app.tdlib.requests(ofType: "createNewBasicGroupChat").count == 1)
            app.clock.advance(by: .seconds(7))
            let created = try await client.call(.post, path, token: App.adminToken, body: Self.creation)
            #expect(created.status == 201)
            let replay = try await client.call(.post, path, token: App.adminToken, body: Self.creation)
            #expect(replay.json["replayed"] == true)
            #expect(replay.json["chat_id"] == .id(Fixtures.basicGroupChatId))
        }
        #expect(await app.tdlib.requests(ofType: "createNewBasicGroupChat").count == 2)
    }
}
