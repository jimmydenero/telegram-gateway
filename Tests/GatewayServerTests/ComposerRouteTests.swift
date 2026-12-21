import Foundation
import GatewayCore
import GatewayServer
import GatewayTestSupport
import HTTPTypes
import HummingbirdTesting
import Synchronization
import TDLibClient
import Testing

@Suite struct ComposerRouteTests {
    static let chat = Fixtures.groupId
    static let path = "/v1/accounts/default/chats/\(chat)/composer/"
    static let token = App.adminToken

    final class State: Sendable {
        let scheduled = Mutex<JSONBox?>(nil)
        let draft = Mutex<JSONBox?>(nil)

        func configure(_ fake: FakeTDLib, forum: Bool = false) async {
            await fake.setMe(userId: 11, displayName: "Casey")
            await fake.add(supergroup: JSONBox([
                "@type": "supergroup", "id": Fixtures.groupSupergroupId, "is_channel": false,
                "is_forum": forum, "status": ["@type": "chatMemberStatusMember"],
            ]))
            var chat = Fixtures.supergroupChat(id: Fixtures.groupId, supergroupId: Fixtures.groupSupergroupId,
                                              title: "Group", isChannel: false).object
            chat["permissions"] = ["can_send_basic_messages": true, "can_send_photos": true, "can_send_videos": true]
            await fake.add(chat: JSONBox(chat))
            await fake.on("getForumTopic") { _ in
                var result: JSONObject = ["@type": "forumTopic", "info": [
                    "chat_id": Fixtures.groupId, "forum_topic_id": 42, "is_closed": false, "is_hidden": false,
                ] as JSONObject]
                result["draft_message"] = self.draft.withLock { $0 }?.object
                return result
            }
            await fake.on("getOption") { _ in ["@type": "optionValueInteger", "value": "1790000000"] }
            await fake.on("getMessageProperties") { _ in
                ["@type": "messageProperties", "can_edit_scheduling_state": true, "can_be_deleted_for_all_users": true, "can_be_replied": true]
            }
            await fake.on("getChatScheduledMessages") { _ in
                let rows = self.scheduled.withLock { $0 }.map { [$0.object] } ?? []
                return ["@type": "messages", "messages": rows, "total_count": rows.count]
            }
            await fake.on("sendMessage") { request in
                guard let state = request.object("options")?.object("scheduling_state") else {
                    throw TDLibError(code: 400, message: "Immediate send forbidden")
                }
                let row = self.row(state)
                self.scheduled.withLock { $0 = row }
                return row.object
            }
            await fake.on("editMessageSchedulingState") { request in
                let row = self.row(request.object("scheduling_state") ?? [:])
                self.scheduled.withLock { $0 = row }
                return ["@type": "ok"]
            }
            await fake.on("deleteMessages") { _ in
                self.scheduled.withLock { $0 = nil }
                return ["@type": "ok"]
            }
            await fake.on("setChatDraftMessage") { request in
                let draft = request.object("draft_message").map(JSONBox.init)
                self.draft.withLock { $0 = draft }
                return ["@type": "ok"]
            }
        }

        func row(_ state: JSONObject) -> JSONBox {
            var message = Fixtures.message(chatId: Fixtures.groupId, id: 1, sender: Fixtures.userSender(11),
                                           isOutgoing: true, content: Fixtures.textContent("Later"), canBeSaved: true).object
            message["id"] = ((state.int64("send_date") ?? 0) << 21) | 12
            message["scheduling_state"] = state
            return JSONBox(message)
        }
    }

    @Test func nativeLifecycleIsBoundToOneLogin() async throws {
        let app = try await MultiAccountApp()
        defer { Task { await app.cleanup() } }
        let (_, first) = try await app.accounts.createAccount(id: "first")
        let (_, selected) = try await app.accounts.createAccount(id: "selected")
        try await app.populate("first", userId: 10)
        try await app.populate("selected", userId: 11)
        let firstSession = try #require(app.ledger.sessions(for: "first").last)
        let other = try #require(await firstSession.requesting() as? FakeTDLib)
        let session = try #require(app.ledger.sessions(for: "selected").last)
        let fake = try #require(await session.requesting() as? FakeTDLib)
        await State().configure(fake)
        try await first.monitor.setMonitoredSet(MonitoredSet(chatIds: [Self.chat]))
        try await selected.monitor.setMonitoredSet(MonitoredSet(chatIds: [Self.chat]))
        let path = "/v1/accounts/selected/chats/\(Self.chat)/composer/"
        let token = MultiAccountApp.adminToken
        let schedule: JSONValue = ["login_user_id": "11", "text": "Later", "silent": true, "send_at": 1790000120]
        let key = try #require(HTTPField.Name("Idempotency-Key"))
        try await app.application.test(.router) { client in
            let created = try await client.call(.post, path + "schedule", token: token, body: schedule, headers: [(key, "one")])
            #expect(created.status == 200)
            #expect(created.json["account_id"] == "selected")
            #expect(created.json["login_user_id"] == "11")
            #expect(created.json["chat_id"] == .id(Self.chat))
            #expect(created.json["version"] == 1)
            #expect(created.json["action"] == "schedule")
            let replay = try await client.call(.post, path + "schedule", token: token, body: schedule, headers: [(key, "one")])
            #expect(replay.json == created.json)
            let list = try await client.call(.post, path + "list", token: token, body: ["login_user_id": "11"])
            #expect(list.json["messages"]?[0] == created.json["message"])
            let id = try #require(created.json["message"]?["id"])
            let revision = try #require(created.json["message"]?["revision"])
            let update: JSONValue = ["id": id, "revision": revision, "send_at": 1790000240, "login_user_id": "11", "idempotency_key": "two"]
            let updated = try await client.call(.post, path + "update", token: token, body: update)
            #expect(updated.json["message"]?["send_at"] == 1790000240)
            #expect(updated.json["message"]?["id"] == id)
            let fresh = try #require(updated.json["message"]?["revision"])
            #expect(fresh != revision)
            let stale = try await client.call(.post, path + "cancel", token: token,
                body: ["id": id, "revision": revision, "login_user_id": "11", "idempotency_key": "stale"])
            #expect(stale.code == "stale_revision")
            let cancelled = try await client.call(.post, path + "cancel", token: token,
                body: ["id": id, "revision": fresh, "login_user_id": "11", "idempotency_key": "three"])
            #expect(cancelled.json["cancelled_id"] == id)
            await fake.setMe(userId: 12, displayName: "Changed")
            let login = try await client.call(.post, path + "schedule", token: token, body: schedule, headers: [(key, "one")])
            #expect(login.code == "login_changed")
        }
        #expect(await other.requests(ofType: "sendMessage").isEmpty)
        let sends = await fake.requests(ofType: "sendMessage")
        #expect(sends.count == 1)
        #expect(sends.first?.object.object("options")?.bool("disable_notification") == true)
        #expect(await fake.requests(ofType: "editMessageSchedulingState").count == 1)
        let deletes = await fake.requests(ofType: "deleteMessages")
        #expect(deletes.count == 1)
        #expect(deletes.first?.object["message_ids"] as? [Int64] == [(Int64(1790000240) << 21) | 12])
    }

    @Test func noFallbackAcrossClockAndRightsChanges() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await State().configure(app.tdlib)
        let (_, grant) = try await app.makeGrant(scopes: [.messagesRead, .messagesSend], chats: .list([Self.chat]))
        let path = Self.path + "schedule"
        let input: JSONValue = ["text": "Later", "login_user_id": "11", "send_at": 1790000100, "idempotency_key": "one"]
        try await app.application.test(.router) { client in
            let denied = try await client.call(.post, path, token: grant, body: input)
            #expect(denied.status == 403)
            await app.tdlib.on("getOption") { _ in
                app.clock.advance(by: .seconds(45))
                return ["@type": "optionValueInteger", "value": "1790000000"]
            }
            let close = try await client.call(.post, path, token: Self.token, body: input)
            #expect(close.status == 400)
            let expired = try await client.call(.post, path, token: Self.token, body: [
                "text": "Later", "login_user_id": "11", "send_at": 1790000000, "idempotency_key": "two",
            ])
            #expect(expired.status == 400)
            await app.tdlib.add(supergroup: JSONBox(["id": Fixtures.groupSupergroupId, "is_channel": false,
                "status": ["@type": "chatMemberStatusRestricted", "is_member": true, "permissions": ["can_send_basic_messages": false]] as JSONObject]))
            let caps = try await client.call(.post, Self.path + "capabilities", token: Self.token, body: ["login_user_id": "11"])
            #expect(caps.json["actions"] == [])
            let refused = try await client.call(.post, path, token: Self.token, body: input)
            #expect(refused.status == 403)
        }
        #expect(await app.tdlib.requests(ofType: "sendMessage").isEmpty)
    }
}
