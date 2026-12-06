import Foundation
import GatewayCore
import GatewayTestSupport
import TDLibClient
import Testing

/// Native replies: `reply_to_message_id` on a send (docs/api.md "Sending messages") and
/// `reply_to` on the message object (docs/events.md "Message object"), against the fake TDLib.
@Suite struct ReplyTests {
    struct Setup {
        let core: Core
        let sender: MessageSender
        let root: URL
        var outbox: URL { root.appendingPathComponent("outbox") }

        init() async throws {
            core = try await Core()
            try await core.monitorDefaults()
            root = FileManager.default.temporaryDirectory.appendingPathComponent("tgw-reply-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("outbox"), withIntermediateDirectories: true)
            let telegram = FakeTelegram(state: .ready, tdlib: core.tdlib)
            sender = MessageSender(
                grants: core.grants, translator: core.translator, telegram: telegram, rateLimiter: RateLimiter(clock: core.clock),
                clock: core.clock, uploadDirectory: root.appendingPathComponent("uploads")
            )
            // The message replied to, in the channel; `sendMessage` succeeds at once with message 1530.
            await core.tdlib.add(message: Fixtures.message(chatId: Fixtures.channelId, id: 1523, sender: Fixtures.chatSender(Fixtures.channelId), content: Fixtures.textContent("v2.4 is out")))
        }

        func succeedSends(replyingTo target: Int64?) async {
            await core.tdlib.on("sendMessage") { request in
                var final = Fixtures.sentMessage(chatId: Fixtures.channelId, id: 1530, text: "Thanks", replyTo: target).object
                if request.object("input_message_content")?.type != "inputMessageText" { final["content"] = Fixtures.photoContent(caption: "Thanks") }
                return final
            }
        }

        func sendRequests() async -> [JSONObject] {
            await core.tdlib.requests(ofType: "sendMessage").map(\.object)
        }
    }

    static let photo: JSONObjectValue = ["kind": "photo", "file_name": "shot.jpg", "mime_type": "image/jpeg", "data_base64": "/9j/4AAQ"]

    // Motley's "reply" button sends a native Telegram reply, given the id as a JSON number or a string
    @Test func replyToMessageIdSendsANativeReply() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.succeedSends(replyingTo: 1523)
        for id: JSONValue in [1523, "1523"] {
            let message = try await s.sender.send(["text": "Thanks", "reply_to_message_id": id], to: Fixtures.channelId, as: .admin)
            #expect(message.replyTo == ReplyTo(chatId: Fixtures.channelId, messageId: 1523))
            #expect(message.json["reply_to"] == ["chat_id": .id(Fixtures.channelId), "message_id": "1523", "quote": nil])
        }
        let requests = await s.sendRequests()
        #expect(requests.count == 2)
        for request in requests {
            #expect(request.object("reply_to")?.type == "inputMessageReplyToMessage")
            #expect(request.object("reply_to")?.int64("message_id") == MessageId.toInternal(1523))
        }
        // The target is looked up before each send, in the same chat.
        let lookups = await s.core.tdlib.requests(ofType: "getMessage").map(\.object)
        #expect(lookups.count == 2)
        #expect(lookups.allSatisfy { $0.int64("chat_id") == Fixtures.channelId && $0.int64("message_id") == MessageId.toInternal(1523) })
    }

    // a photo sent from Motley as a reply is threaded too
    @Test func mediaIsSentAsAReply() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        await s.succeedSends(replyingTo: 1523)
        let message = try await s.sender.send(["media": .object(ReplyTests.photo), "reply_to_message_id": 1523], to: Fixtures.channelId, as: .admin)
        #expect(message.replyTo?.messageId == 1523)
        let request = try #require(await s.sendRequests().first)
        #expect(request.object("input_message_content")?.type == "inputMessagePhoto")
        #expect(request.object("reply_to")?.int64("message_id") == MessageId.toInternal(1523))
    }

    // replying to a deleted message fails loudly instead of posting an unthreaded message
    @Test func aMissingTargetIsRefusedAndNothingIsSent() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let (grant, _) = try await s.core.makeGrant(scopes: [.messagesSend])
        let missing = await apiError { try await s.sender.send(["text": "Thanks", "reply_to_message_id": 1999], to: Fixtures.channelId, as: .app(grant)) }
        #expect(missing?.status == 404 && missing?.code == "reply_target_not_found")
        #expect(missing?.details["chat_id"] == .id(Fixtures.channelId) && missing?.details["message_id"] == "1999")
        // The older `reply_to` field is checked the same way.
        #expect(await apiError { try await s.sender.send("Thanks", to: Fixtures.channelId, replyTo: 1999, as: .app(grant)) }?.code == "reply_target_not_found")
        // Media too.
        #expect(await apiError { try await s.sender.send(["media": .object(ReplyTests.photo), "reply_to_message_id": 1999], to: Fixtures.channelId, as: .admin) }?.code == "reply_target_not_found")
        // TDLib's other way of saying the id is no good.
        await s.core.tdlib.on("getMessage") { _ in throw TDLibError(code: 400, message: "MESSAGE_ID_INVALID") }
        #expect(await apiError { try await s.sender.send(["text": "Thanks", "reply_to_message_id": 1523], to: Fixtures.channelId, as: .admin) }?.code == "reply_target_not_found")
        // A copy still being sent has only a local id: TDLib would drop a reply to it.
        let pending = Fixtures.pendingMessage(chatId: Fixtures.channelId, localId: Fixtures.localMessageId(9), text: "sending")
        await s.core.tdlib.on("getMessage") { _ in pending.object }
        #expect(await apiError { try await s.sender.send(["text": "Thanks", "reply_to_message_id": 1523], to: Fixtures.channelId, as: .admin) }?.code == "reply_target_not_found")
        // Any other failure of the lookup is Telegram's, as for a send.
        await s.core.tdlib.on("getMessage") { _ in throw TDLibError(code: 500, message: "Request aborted") }
        #expect(await apiError { try await s.sender.send(["text": "Thanks", "reply_to_message_id": 1523], to: Fixtures.channelId, as: .admin) }?.code == "send_failed")
        #expect(await s.sendRequests().isEmpty)
        // Nothing was written for the photo either.
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: s.root.appendingPathComponent("uploads").path)) ?? []).isEmpty)
    }

    // a big video whose reply target is gone stays in outbox/ for the app to retry or delete
    @Test func aRefusedReplyLeavesTheOutboxFileInPlace() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = s.outbox.appendingPathComponent("clip.mov")
        try Data("movie".utf8).write(to: source)
        let body: JSONObjectValue = ["media": ["kind": "video", "file_name": "clip.mov", "mime_type": "video/quicktime", "file_path": .string(source.path)], "reply_to_message_id": 1999]
        #expect(await apiError { try await s.sender.send(body, to: Fixtures.channelId, as: .admin) }?.code == "reply_target_not_found")
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(await s.sendRequests().isEmpty)
    }

    @Test func badReplyIdsAreRefusedBeforeTelegram() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        for bad: JSONValue in [0, -5, 1.5, "abc", "0", true, nil, ["1523"], 9_007_199_254_740_992] {
            let error = await apiError { try await s.sender.send(["text": "Thanks", "reply_to_message_id": bad], to: Fixtures.channelId, as: .admin) }
            #expect(error?.code == "invalid_request" && error?.details["field"] == "reply_to_message_id", "\(bad)")
        }
        let both = await apiError { try await s.sender.send(["text": "Thanks", "reply_to": "1523", "reply_to_message_id": 1523], to: Fixtures.channelId, as: .admin) }
        #expect(both?.code == "invalid_request" && both?.details["field"] == "reply_to_message_id")
        #expect(await s.core.tdlib.requests(ofType: "getMessage").isEmpty)
        #expect(await s.sendRequests().isEmpty)
    }

    // Motley shows which message an incoming reply answers, with the quoted passage when there is one
    @Test func messagesCarryTheReplyAndItsQuote() async throws {
        let core = try await Core()
        let quoted = Fixtures.message(
            chatId: Fixtures.groupId, id: 1524, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("Agreed"),
            replyTo: (Fixtures.groupId, 1519), replyQuote: "fails on large files"
        )
        let result = try await core.translator.translate(update: Fixtures.updateNewMessage(quoted))
        guard case .messageNew(let tm) = result.first else { Issue.record("expected messageNew"); return }
        #expect(tm.message.replyTo == ReplyTo(chatId: Fixtures.groupId, messageId: 1519, quote: "fails on large files"))
        #expect(tm.message.json["reply_to"] == ["chat_id": .id(Fixtures.groupId), "message_id": "1519", "quote": "fails on large files"])

        let plain = Fixtures.message(chatId: Fixtures.groupId, id: 1525, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("Hi"))
        let translated = try await core.translator.translateMessage(plain).message
        #expect(translated.replyTo == nil && translated.json["reply_to"] == .null)

        // A message recorded before quotes were carried decodes with none.
        let old = Data(#"{"chatId":-1001987654321,"messageId":1519}"#.utf8)
        #expect(try JSONDecoder().decode(ReplyTo.self, from: old) == ReplyTo(chatId: -1001987654321, messageId: 1519))
    }
}
