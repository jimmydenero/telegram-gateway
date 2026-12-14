import Foundation
import GatewayCore
import GatewayServer
import GatewayTestSupport
import HummingbirdTesting
import TDLibClient
import Testing

/// `contacts:read` (docs/grants.md): the other person's phone, presence, bio and groups in common
/// reach only an app that holds it; `chats:read` alone sees the chat exactly as before.
@Suite struct ContactsScopeTests {
    private func appWithAda() async throws -> App {
        let app = try await App()
        var ada = Fixtures.user(id: Fixtures.adaId, first: "Ada", last: "Lovelace", username: "ada").object
        ada["phone_number"] = "15550001234"
        ada["status"] = ["@type": "userStatusOnline", "expires": 1_790_000_300] as JSONObject
        await app.tdlib.add(user: JSONBox(ada))
        await app.tdlib.on("getUserFullInfo") { _ in
            ["@type": "userFullInfo", "bio": ["@type": "formattedText", "text": "Analyst"] as JSONObject, "group_in_common_count": 2]
        }
        try await app.deps.monitor.setMonitoredSet(MonitoredSet(chatIds: [Fixtures.privateChatId]))
        return app
    }

    @Test func theUserObjectGoesOnlyToAnAppHoldingContactsRead() async throws {
        let app = try await appWithAda()
        let chats = GrantChats.list([Fixtures.privateChatId])
        let (_, plain) = try await app.makeGrant(scopes: [.chatsRead], chats: chats)
        let (_, contacts) = try await app.makeGrant(scopes: [.chatsRead, .contactsRead], chats: chats)
        try await app.application.test(.router) { client in
            let list = try await client.call(.get, "/v1/chats", token: plain)
            #expect(list.json["chats"]?.arrayValue?.first?["id"] == .id(Fixtures.privateChatId))
            #expect(list.json["chats"]?.arrayValue?.first?["user"] == nil)
            let single = try await client.call(.get, "/v1/chats/\(Fixtures.privateChatId)", token: plain)
            #expect(single.status == 200 && single.json["chat"]?["user"] == nil)
            #expect(await app.tdlib.requests(ofType: "getUserFullInfo").isEmpty)

            let withList = try await client.call(.get, "/v1/chats", token: contacts)
            #expect(withList.json["chats"]?.arrayValue?.first?["user"]?["phone_number"] == "+15550001234")
            let withSingle = try await client.call(.get, "/v1/chats/\(Fixtures.privateChatId)", token: contacts)
            #expect(withSingle.json["chat"]?["user"]?["bio"] == "Analyst")
            #expect(withSingle.json["chat"]?["user"]?["groups_in_common"] == 2)
        }
    }

    @Test func presenceEventsGoOnlyToAnAppHoldingContactsRead() async throws {
        let app = try await appWithAda()
        let chats = GrantChats.list([Fixtures.privateChatId])
        let (_, plain) = try await app.makeGrant(scopes: [.chatsRead], chats: chats)
        let (_, contacts) = try await app.makeGrant(scopes: [.chatsRead, .contactsRead], chats: chats)
        _ = try await app.deps.translator.chatInfo(Fixtures.privateChatId)
        await app.deps.monitor.handle(update: JSONBox([
            "@type": "updateUserStatus", "user_id": Fixtures.adaId,
            "status": ["@type": "userStatusOffline", "was_online": 1_790_000_100] as JSONObject,
        ]))
        // Another change of the same chat, which a chats:read app still sees, now without the user.
        await app.deps.monitor.handle(update: Fixtures.updateChatNotificationSettings(chatId: Fixtures.privateChatId, useDefaultMute: false, muteFor: 3600))
        try await app.application.test(.router) { client in
            let seen = try await client.call(.get, "/v1/events", token: contacts)
            let withUser = seen.json["events"]?.arrayValue?.filter { $0["changes"] == ["user"] } ?? []
            #expect(withUser.count == 1 && withUser.first?["chat"]?["user"]?["status"]?["type"] == "offline")

            let blind = try await client.call(.get, "/v1/events", token: plain)
            let events = blind.json["events"]?.arrayValue ?? []
            #expect(!events.contains { $0["changes"] == ["user"] })
            #expect(events.allSatisfy { $0["chat"]?["user"] == nil })
            #expect(blind.json["next_since"] == seen.json["next_since"])
        }
    }

    @Test func theScopeIsRequestableAndTheAdminSeesTheUser() async throws {
        let app = try await appWithAda()
        try await app.application.test(.router) { client in
            let request = try await client.call(.post, "/v1/access-requests", body: ["name": "Inbox", "description": "Shows who you talk to", "scopes": ["chats:read", "contacts:read"], "requested_chats": "any"])
            #expect(request.status == 201)
            let chat = try await client.call(.get, "/v1/chats/\(Fixtures.privateChatId)", token: App.adminToken)
            #expect(chat.json["chat"]?["user"]?["phone_number"] == "+15550001234")
        }
    }
}
