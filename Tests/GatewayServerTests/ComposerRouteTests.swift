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
        let otherSchedule = Mutex<JSONBox?>(nil)
        let permissionChecks = Mutex(0)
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
                var rows = self.scheduled.withLock { $0 }.map { [$0.object] } ?? []
                if let other = self.otherSchedule.withLock({ $0 }) { rows.append(other.object) }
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
            message["id"] = (((state.int64("send_date") ?? 0) - (1 << 30)) << 21) | 12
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
            var retry = try #require(schedule.objectValue)
            retry["idempotency_key"] = "one"
            let replay = try await client.call(.post, path + "schedule", token: token, body: .object(retry))
            #expect(replay.json == created.json)
            retry["text"] = "Changed"
            let conflict = try await client.call(.post, path + "schedule", token: token, body: .object(retry))
            #expect(conflict.code == "idempotency_conflict")
            let list = try await client.call(.post, path + "list", token: token, body: ["login_user_id": "11"])
            #expect(list.json["messages"]?[0] == created.json["message"])
            let id = try #require(created.json["message"]?["id"])
            let revision = try #require(created.json["message"]?["revision"])
            let close = try await client.call(.post, path + "update", token: token, body: [
                "id": id, "revision": revision, "send_at": 1790000005, "login_user_id": "11", "idempotency_key": "close",
            ])
            #expect(close.status == 400)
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
        #expect(deletes.first?.object["message_ids"] as? [Int64] == [((Int64(1790000240) - (1 << 30)) << 21) | 12])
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

extension ComposerRouteTests {
    static func target(topic: Int = 42, saved: Bool = true) -> JSONBox {
        Fixtures.message(chatId: chat, id: 71, sender: Fixtures.userSender(17), content: Fixtures.textContent("Original"),
                         topic: Fixtures.forumTopic(topic), canBeSaved: saved)
    }

    @Test func draftsCompareRevisionsAndPreserveTopicAndReply() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        let state = State()
        await state.configure(app.tdlib, forum: true)
        await app.tdlib.add(message: Self.target())
        let read: JSONValue = ["login_user_id": "11", "topic_id": "42"]
        try await app.application.test(.router) { client in
            let empty = try await client.call(.post, Self.path + "draft", token: Self.token, body: read)
            #expect(empty.json["draft"]?["text"] == "")
            let revision = try #require(empty.json["draft"]?["revision"])
            let path = Self.path + "save_draft"
            let saved = try await client.call(.post, path, token: Self.token, body: [
                "login_user_id": "11", "topic_id": "42", "reply_to": "71", "revision": revision,
                "text": "Thanks", "idempotency_key": "save",
            ])
            #expect(saved.json["topic_id"] == "42")
            #expect(saved.json["draft"]?["reply_to"] == "71")
            #expect(saved.json["draft"]?["text"] == "Thanks")
            let fresh = try #require(saved.json["draft"]?["revision"])
            let stale = try await client.call(.post, path, token: Self.token, body: [
                "login_user_id": "11", "topic_id": "42", "revision": revision, "text": "", "idempotency_key": "stale",
            ])
            #expect(stale.code == "stale_revision")
            let clear = try await client.call(.post, path, token: Self.token, body: [
                "login_user_id": "11", "topic_id": "42", "revision": fresh, "text": "", "idempotency_key": "clear",
            ])
            #expect(clear.json["draft"] == empty.json["draft"])
            state.draft.withLock { $0 = JSONBox(["@type": "draftMessage", "content": ["@type": "draftMessageContentVoiceNote"]]) }
            let unsupported = try await client.call(.post, path, token: Self.token, body: [
                "login_user_id": "11", "topic_id": "42", "revision": revision, "text": "overwrite", "idempotency_key": "rich",
            ])
            #expect(unsupported.code == "unsupported_content")
        }
        let writes = await app.tdlib.requests(ofType: "setChatDraftMessage")
        #expect(writes.count == 2)
        #expect(writes.first?.object.object("topic_id")?.int("forum_topic_id") == 42)
        #expect(writes.first?.object.object("draft_message")?.object("reply_to")?.int64("message_id") == MessageId.toInternal(71))
        #expect(writes.last?.object["draft_message"] is NSNull)
    }

    static func sent(_ id: Int64, album: String = "0") -> JSONBox {
        Fixtures.message(chatId: chat, id: id, sender: Fixtures.userSender(11), isOutgoing: true,
                         content: Fixtures.textContent("Hi"), replyTo: (chat, 71), albumId: album, topic: Fixtures.forumTopic(42))
    }

    @Test func albumsNeverResolveCallerReferencesOrAcceptAppGrants() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try await App(uploadDirectory: directory)
        try await app.monitorDefaults()
        await State().configure(app.tdlib)
        let (_, grant) = try await app.makeGrant(scopes: [.messagesSend], chats: .list([Self.chat]))
        let photo: JSONValue = ["kind": "photo", "file_name": "a.jpg", "mime_type": "image/jpeg", "data_base64": "AQI="]
        let path = Self.path + "album"
        try await app.application.test(.router) { client in
            let denied = try await client.call(.post, path, token: grant, body: [
                "login_user_id": "11", "media": [photo, photo], "idempotency_key": "grant",
            ])
            #expect(denied.status == 403)
            for field in ["file_path", "url", "file_id", "upload_id"] {
                var reference = try #require(photo.objectValue)
                reference["data_base64"] = nil
                reference[field] = "unauthorized"
                let result = try await client.call(.post, path, token: Self.token, body: [
                    "login_user_id": "11", "media": [photo, .object(reference)], "idempotency_key": .string(field),
                ])
                #expect(result.code == "unsupported_content")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(await app.tdlib.requests(ofType: "sendMessageAlbum").isEmpty)
        #expect(await app.tdlib.requests(ofType: "sendMessage").isEmpty)
    }

    @Test func albumAndTopicSendRequireConfirmedIds() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try await App(uploadDirectory: directory)
        try await app.monitorDefaults()
        await State().configure(app.tdlib, forum: true)
        await app.tdlib.add(message: Self.target())
        await app.tdlib.on("sendMessageAlbum") { _ in
            ["@type": "messages", "messages": [801, 802].map { id -> JSONObject in
                ["chat_id": Self.chat, "id": id, "sending_state": ["@type": "messageSendingStatePending"]]
            }]
        }
        // Real verdicts can arrive before the HTTP task starts waiting and out of order.
        for id: Int64 in [802, 801] {
            await app.deps.sender.observe(JSONBox(["@type": "updateMessageSendSucceeded", "old_message_id": id,
                                                   "message": Self.sent(id - 700, album: "77").object]))
        }
        await app.tdlib.on("sendMessage") { _ in Self.sent(103).object }
        let photo: JSONValue = ["kind": "photo", "file_name": "a.jpg", "mime_type": "image/jpeg", "data_base64": "AQI=", "caption": "Hi"]
        let video: JSONValue = ["kind": "video", "file_name": "v.mp4", "mime_type": "video/mp4", "data_base64": "AwQ="]
        let body: JSONValue = ["login_user_id": "11", "topic_id": "42", "reply_to": "71", "silent": true,
                               "media": [photo, video], "idempotency_key": "album"]
        try await app.application.test(.router) { client in
            let result = try await client.call(.post, Self.path + "album", token: Self.token, body: body)
            #expect(result.json["message_ids"] == ["101", "102"])
            let replay = try await client.call(.post, Self.path + "album", token: Self.token, body: body)
            #expect(replay.json == result.json)
            let invalid = try await client.call(.post, Self.path + "album", token: Self.token, body: [
                "login_user_id": "11", "topic_id": "42", "media": [video, photo], "idempotency_key": "caption",
            ])
            #expect(invalid.code == "unsupported_content")
            let send = try await client.call(.post, Self.path + "send", token: Self.token, body: [
                "login_user_id": "11", "topic_id": "42", "reply_to": "71", "text": "Hi", "silent": true, "idempotency_key": "send",
            ])
            #expect(send.json["message_ids"] == ["103"])
            for target in [Self.target(topic: 43), Self.target(saved: false)] {
                await app.tdlib.add(message: target)
                let refused = try await client.call(.post, Self.path + "send", token: Self.token, body: [
                    "login_user_id": "11", "topic_id": "42", "reply_to": "71", "text": "Hi", "idempotency_key": .string(UUID().uuidString),
                ])
                #expect(refused.status == 403)
            }
        }
        for type in ["sendMessageAlbum", "sendMessage"] {
            let writes = await app.tdlib.requests(ofType: type)
            #expect(writes.count == 1)
            #expect(writes.first?.object.int64("chat_id") == Self.chat)
            #expect(writes.first?.object.object("topic_id")?.int("forum_topic_id") == 42)
            #expect(writes.first?.object.object("reply_to")?.int64("message_id") == MessageId.toInternal(71))
            #expect(writes.first?.object.object("options")?.bool("disable_notification") == true)
        }
        let album = await app.tdlib.requests(ofType: "sendMessageAlbum").first
        let contents = try #require(album?.object["input_message_contents"] as? [JSONObject])
        #expect(contents.map(\.type) == ["inputMessagePhoto", "inputMessageVideo"])
        #expect(contents.first?.object("caption")?.string("text") == "Hi")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}

extension ComposerRouteTests {
    @Test func unsupportedDestinationsNeverDispatch() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await State().configure(app.tdlib)
        let request: JSONValue = ["login_user_id": "11", "text": "Later", "send_at": 1790000120, "idempotency_key": "write"]
        try await app.application.test(.router) { client in
            let channel = "/v1/accounts/default/chats/\(Fixtures.channelId)/composer/schedule"
            let blocked = try await client.call(.post, channel, token: Self.token, body: request)
            #expect(blocked.status == 403)
            for type in ["chatTypeSecret", "chatTypeSupergroup"] {
                await app.tdlib.add(chat: JSONBox([
                    "@type": "chat", "id": Self.chat, "has_protected_content": type == "chatTypeSupergroup",
                    "permissions": ["can_send_basic_messages": true],
                    "type": ["@type": type, "supergroup_id": Fixtures.groupSupergroupId, "is_channel": false] as JSONObject,
                ]))
                let result = try await client.call(.post, Self.path + "schedule", token: Self.token, body: request)
                #expect(result.status == 403)
            }
            let unscoped = try await client.call(.post, "/v1/chats/\(Self.chat)/composer/schedule", token: Self.token, body: request)
            #expect(unscoped.status == 404)
        }
        #expect(await app.tdlib.requests(ofType: "sendMessage").isEmpty)
    }

    @Test func missingConfirmationCannotBecomeAnImmediateRetry() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await State().configure(app.tdlib)
        await app.tdlib.on("sendMessage") { _ in Self.sent(91).object }
        let body: JSONValue = ["login_user_id": "11", "text": "Later", "send_at": 1790000120, "idempotency_key": "uncertain"]
        try await app.application.test(.router) { client in
            let path = Self.path + "schedule"
            let first = try await client.call(.post, path, token: Self.token, body: body)
            #expect(first.status >= 400)
            let retry = try await client.call(.post, path, token: Self.token, body: body)
            #expect(retry.code == "composer_pending")
        }
        let requests = await app.tdlib.requests(ofType: "sendMessage")
        #expect(requests.count == 1)
        #expect(requests.first?.object.object("options")?.object("scheduling_state")?.int("send_date") == 1790000120)
    }
}

extension ComposerRouteTests {
    @Test func cloudDraftChangesDuringFinalPermissionCheck() async throws {
        let app = try await App()
        let state = State()
        await state.configure(app.tdlib)
        let chat = Fixtures.privateChatId
        try await app.deps.monitor.setMonitoredSet(MonitoredSet(chatIds: [chat]))
        await app.tdlib.on("getChat") { _ in
            var result = Fixtures.privateChat(userId: chat, title: "Personal").object
            result["draft_message"] = state.draft.withLock { $0 }?.object
            return result
        }
        await app.tdlib.on("canSendMessageToUser") { _ in
            // Read, initial write permission, then the final pre-dispatch check.
            let count = state.permissionChecks.withLock { $0 += 1; return $0 }
            if count == 3 {
                let content: JSONObject = ["@type": "draftMessageContentText", "text": Fixtures.formattedText("Newer")]
                state.draft.withLock { $0 = JSONBox(["@type": "draftMessage", "content": content]) }
            }
            return ["@type": "canSendMessageToUserResultOk"]
        }
        let path = "/v1/accounts/default/chats/\(chat)/composer/"
        try await app.application.test(.router) { client in
            let original = try await client.call(.post, path + "draft", token: Self.token, body: ["login_user_id": "11"])
            let revision = try #require(original.json["draft"]?["revision"])
            let save = try await client.call(.post, path + "save_draft", token: Self.token, body: [
                "login_user_id": "11", "revision": revision, "text": "Older", "idempotency_key": "draft-race",
            ])
            #expect(save.code == "stale_revision")
        }
        #expect(await app.tdlib.requests(ofType: "setChatDraftMessage").isEmpty)
    }

    @Test func lostReplyDuringAlbumPreparationAbortsAndCleansFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try await App(uploadDirectory: directory)
        try await app.monitorDefaults()
        let state = State()
        await state.configure(app.tdlib, forum: true)
        await app.tdlib.on("getForumTopic") { _ in
            state.permissionChecks.withLock { $0 += 1 }
            return ["@type": "forumTopic", "info": [
                "chat_id": Self.chat, "forum_topic_id": 42, "is_closed": false, "is_hidden": false,
            ] as JSONObject]
        }
        await app.tdlib.on("getMessage") { _ in
            if state.permissionChecks.withLock({ $0 }) > 1 { throw TDLibError(code: 404, message: "Gone") }
            return Self.target().object
        }
        let photo: JSONValue = ["kind": "photo", "file_name": "a.jpg", "mime_type": "image/jpeg", "data_base64": "AQI="]
        try await app.application.test(.router) { client in
            let response = try await client.call(.post, Self.path + "album", token: Self.token, body: [
                "login_user_id": "11", "topic_id": "42", "reply_to": "71", "media": [photo, photo], "idempotency_key": "lost",
            ])
            #expect(response.code == "reply_target_not_found")
        }
        #expect(await app.tdlib.requests(ofType: "sendMessageAlbum").isEmpty)
        #expect(await app.tdlib.requests(ofType: "sendMessage").isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func knownTextRemainsEditableBesideUnsupportedMedia() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        let state = State()
        await state.configure(app.tdlib)
        let date: JSONObject = ["@type": "messageSchedulingStateSendAtDate", "send_date": 1790000120, "repeat_period": 0]
        var photo = state.row(date).object
        photo["content"] = Fixtures.photoContent(caption: "Separate photo")
        let duplicate = JSONBox(photo)
        photo["id"] = try #require(photo.int64("id")) + 8
        let separate = JSONBox(photo)
        state.otherSchedule.withLock { $0 = separate }
        try await app.application.test(.router) { client in
            let created = try await client.call(.post, Self.path + "schedule", token: Self.token, body: [
                "login_user_id": "11", "text": "Later", "send_at": 1790000120, "idempotency_key": "start",
            ])
            let id = try #require(created.json["message"]?["id"])
            let revision = try #require(created.json["message"]?["revision"])
            let list = try await client.call(.post, Self.path + "list", token: Self.token, body: ["login_user_id": "11"])
            #expect(list.code == "unsupported_content")
            state.otherSchedule.withLock { $0 = duplicate }
            let ambiguous = try await client.call(.post, Self.path + "cancel", token: Self.token, body: [
                "login_user_id": "11", "id": id, "revision": revision, "idempotency_key": "ambiguous",
            ])
            #expect(ambiguous.code == "stale_revision")
            state.otherSchedule.withLock { $0 = separate }
            let update = try await client.call(.post, Self.path + "update", token: Self.token, body: [
                "login_user_id": "11", "id": id, "revision": revision, "send_at": 1790000240, "idempotency_key": "edit",
            ])
            let fresh = try #require(update.json["message"]?["revision"])
            let cancel = try await client.call(.post, Self.path + "cancel", token: Self.token, body: [
                "login_user_id": "11", "id": id, "revision": fresh, "idempotency_key": "cancel",
            ])
            #expect(cancel.json["cancelled_id"] == id)
        }
        #expect(await app.tdlib.requests(ofType: "deleteMessages").count == 1)
    }

    @Test func localRateLimitDoesNotReserveTheWriteKey() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await State().configure(app.tdlib)
        for _ in 0..<MessageSender.sendsPerMinute {
            _ = await app.deps.rateLimiter.hit("send:default:admin", limit: MessageSender.sendsPerMinute)
        }
        let body: JSONValue = ["login_user_id": "11", "text": "Later", "send_at": 1790000300, "idempotency_key": "limited"]
        try await app.application.test(.router) { client in
            let path = Self.path + "schedule"
            let limited = try await client.call(.post, path, token: Self.token, body: body)
            #expect(limited.status == 429)
            #expect(await app.tdlib.requests(ofType: "sendMessage").isEmpty)
            app.clock.advance(by: .seconds(60))
            let retry = try await client.call(.post, path, token: Self.token, body: body)
            #expect(retry.status == 200)
            #expect(retry.json["message"]?["text"] == "Later")
        }
        #expect(await app.tdlib.requests(ofType: "sendMessage").count == 1)
    }
}

extension ComposerRouteTests {
    @Test(arguments: ["complete", "allLate", "failed", "differentAlbum", "wrongLogin", "duplicateId", "missingReply"])
    func lateAlbumVerdictsNeverResend(outcome: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try await App(uploadDirectory: directory)
        try await app.monitorDefaults()
        await State().configure(app.tdlib, forum: true)
        await app.tdlib.add(message: Self.target())
        await app.tdlib.on("sendMessageAlbum") { _ in
            ["@type": "messages", "messages": [801, 802, 803].map { id -> JSONObject in
                ["chat_id": Self.chat, "id": id, "sending_state": ["@type": "messageSendingStatePending"]]
            }]
        }
        let sender = app.deps.sender
        // Exercise both a mixed batch and a batch whose first item also times out.
        let delayedFirst = outcome == "allLate" || outcome == "missingReply"
        var initial = Self.sent(101, album: "77").object
        if outcome == "missingReply" { initial["reply_to"] = nil }
        let firstVerdict = JSONBox(["@type": "updateMessageSendSucceeded", "old_message_id": 801, "message": initial])
        if !delayedFirst { await sender.observe(firstVerdict) }
        let photo: JSONValue = ["kind": "photo", "file_name": "a.jpg", "mime_type": "image/jpeg", "data_base64": "AQI="]
        let body: JSONValue = ["login_user_id": "11", "topic_id": "42", "reply_to": "71",
                               "media": [photo, photo, photo], "idempotency_key": "late"]
        let path = Self.path + "album"
        let clock = app.clock
        try await app.application.test(.router) { client in
            async let first = client.call(.post, path, token: Self.token, body: body)
            try await clock.waitForSleepers(delayedFirst ? 3 : 2)
            clock.advance(by: .seconds(31))
            let timeout = try await first
            #expect(timeout.code == "send_timeout")
            await sender.observe(JSONBox(["@type": "updateMessageSendSucceeded", "old_message_id": 803,
                                          "message": Self.sent(103, album: "77").object]))
            let partial = try await client.call(.post, path, token: Self.token, body: body)
            #expect(partial.code == "composer_pending")
            var last = Self.sent(outcome == "duplicateId" ? 103 : 102, album: outcome == "differentAlbum" ? "88" : "77").object
            if outcome == "wrongLogin" { last["sender_id"] = Fixtures.userSender(12) }
            await sender.observe(JSONBox(["@type": outcome == "failed" ? "updateMessageSendFailed" : "updateMessageSendSucceeded",
                                          "old_message_id": 802, "message": last]))
            if delayedFirst { await sender.observe(firstVerdict) }
            var changed = try #require(body.objectValue)
            changed["silent"] = true
            let conflict = try await client.call(.post, path, token: Self.token, body: .object(changed))
            #expect(conflict.code == "idempotency_conflict")
            let retry = try await client.call(.post, path, token: Self.token, body: body)
            if outcome == "complete" || outcome == "allLate" {
                #expect(retry.status == 200)
                #expect(retry.json["message_ids"] == ["101", "102", "103"])
                let replay = try await client.call(.post, path, token: Self.token, body: body)
                #expect(replay.json == retry.json)
            } else {
                #expect(retry.code == "composer_pending")
            }
        }
        #expect(await app.tdlib.requests(ofType: "sendMessageAlbum").count == 1)
        #expect(await app.tdlib.requests(ofType: "sendMessage").isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
