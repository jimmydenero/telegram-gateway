import GatewayCore
import GatewayTestSupport
import HTTPTypes
import HummingbirdTesting
import TDLibClient
import Testing

@Suite struct DeletionRouteTests {
    // protects: an older approval client echoing every requested scope cannot accidentally grant deletion
    @Test func implicitApprovalRejected() async throws {
        let app = try await App()
        await DeletionFixtures.install(app.tdlib)
        let chat = Fixtures.privateChatId
        try await app.deps.monitor.setMonitoredSet(MonitoredSet(chatIds: [chat, Fixtures.groupId]))
        let requested: JSONValue = ["history:read", "chats:delete", "groups:read", "groups:leave", "deletion:both"]
        try await app.application.test(.router) { client in
            let created = try await client.call(.post, "/v1/access-requests", body: [
                "name": "Example", "description": "History", "scopes": requested, "requested_chats": "any"
            ])
            let id = try #require(created.json["request_id"]?.stringValue)
            let path = "/v1/admin/access-requests/\(id)/approve"
            var approval: JSONObjectValue = ["chat_ids": [.id(chat), .id(Fixtures.groupId)], "scopes": requested]
            let echo = try await client.call(.post, path, token: App.adminToken, body: .object(approval))
            #expect(echo.status >= 400)
            // Approve group reads and private chat deletion for self, withholding leave and both copies.
            approval["scopes"] = ["groups:read", "history:read", "chats:delete"]
            approval["confirm_deletion_scopes"] = true
            let approved = try await client.call(.post, path, token: App.adminToken, body: .object(approval))
            #expect(approved.status == 200)
            let poll = try await client.call(.get, "/v1/access-requests/\(id)")
            let token = try #require(poll.json["token"]?.stringValue)
            let groups = try await client.call(.get, "/v1/accounts/default/groups/capabilities", token: token)
            #expect(groups.json["actions"] == ["getGroup"])
            let options = "/v1/accounts/default/chats/\(chat)/deletion/options"
            let own = try await client.call(.post, options, token: token, body: ["operation": "deleteChat", "scope": "self"])
            #expect(own.json["confirmation"]?.stringValue != nil)
            let both = try await client.call(.post, options, token: token, body: ["operation": "deleteChat", "scope": "both"])
            #expect(both.json["missing_scopes"] == ["deletion:both"])
            #expect(both.json["confirmation"] == nil)
        }
    }

    // protects: a confirmation cannot cross account paths, grants or selection boundaries even for the same public IDs
    @Test func accountAndGrantBinding() async throws {
        let app = try await MultiAccountApp()
        let chat = Fixtures.privateChatId
        let admin = MultiAccountApp.adminToken
        try await app.application.test(.router) { client in
            _ = try await client.call(.get, "/v1/admin/status", token: admin)
            let second = try await client.call(.post, "/v1/accounts", token: admin, body: ["label": "Second"])
            let other = try #require(second.json["account"]?["id"]?.stringValue)
            for id in ["default", other] {
                let session = try #require(app.ledger.sessions(for: id).last)
                let tdlib = try #require(await session.requesting() as? FakeTDLib)
                await Fixtures.populate(tdlib)
                await DeletionFixtures.install(tdlib)
                let runtime = try #require(await app.accounts.runtime(for: id))
                try await runtime.monitor.setMonitoredSet(MonitoredSet(chatIds: [chat]))
            }
            let account = try #require(await app.accounts.runtime(for: "default"))
            let grant = try await account.grants.create(name: "App", description: "Delete incoming", scopes: [.historyRead, .deleteIncoming, .deleteBoth], chats: .list([chat]), webhookUrl: nil)
            let base = "/v1/accounts/default/chats/\(chat)/deletion/"
            let body: JSONObjectValue = ["operation": "deleteMessages", "scope": "both", "message_ids": ["11"]]
            let preview = try await client.call(.post, base + "options", token: grant.token, body: .object(body))
            let token = try #require(preview.json["confirmation"]?.stringValue)
            var request = body
            request["confirmation"] = .string(token)
            let path = base + "deleteMessages"
            let unconfirmed = try await client.call(.post, path, token: grant.token, body: .object(body))
            #expect(unconfirmed.status >= 400)
            let stolen = try await client.call(.post, path, token: admin, body: .object(request))
            #expect(stolen.status >= 400)
            let cross = try await client.call(.post, "/v1/accounts/\(other)/chats/\(chat)/deletion/deleteMessages", token: grant.token, body: .object(request))
            #expect(cross.status >= 400)
            var changed = request
            changed["message_ids"] = ["12"]
            let wrong = try await client.call(.post, path, token: grant.token, body: .object(changed))
            #expect(wrong.status >= 400)
            let ok = try await client.call(.post, path, token: grant.token, body: .object(request))
            #expect(ok.json["account_id"] == "default" && ok.json["outcome"] == "acknowledged")
            let replay = try await client.call(.post, path, token: grant.token, body: .object(request))
            #expect(replay.status >= 400)
            for id in ["default", other] {
                let session = try #require(app.ledger.sessions(for: id).last)
                let tdlib = try #require(await session.requesting() as? FakeTDLib)
                let sent = await tdlib.requests(ofType: "deleteMessages")
                #expect(sent.count == (id == "default" ? 1 : 0))
                if id == "default" { #expect(sent.first?.object.bool("revoke") == true) }
            }
        }
        await app.cleanup()
    }
}
