import Foundation
import TDLibClient

public enum ComposerAction: String, CaseIterable, Sendable {
    case capabilities, list, schedule, update, cancel, draft, saveDraft = "save_draft", album, send

    public var writes: Bool { self != .capabilities && self != .list && self != .draft }

    var fields: Set<String> {
        switch self {
        case .capabilities, .list, .draft: []
        case .schedule: ["text", "reply_to", "silent", "send_at"]
        case .update: ["id", "revision", "send_at"]
        case .cancel: ["id", "revision"]
        case .saveDraft: ["text", "revision", "reply_to"]
        case .album: ["media", "reply_to", "silent"]
        case .send: ["text", "reply_to", "silent"]
        }
    }

    static let denied = APIError(status: 403, code: "composer_forbidden", message: "This chat, topic or permission does not allow the action.")
    static let unsupported = APIError(status: 422, code: "unsupported_content", message: "Use Telegram to manage this content.")
    static let stale = APIError(status: 409, code: "stale_revision", message: "Refresh the composer before making this change.")
    static let changed = APIError(status: 409, code: "login_changed", message: "Check the signed-in Telegram user.")
    static let unconfirmed = APIError(status: 502, code: "composer_unconfirmed", message: "Telegram did not confirm the requested result. Check Telegram before retrying.")
}

struct ComposerRequest: Sendable {
    let action: ComposerAction
    let body: JSONObjectValue
    let account: String
    let login: Int64
    let chat: Int64
    let topic: Int64?
    let reply: Int64?
    let silent: Bool
    let sendAt: Int?
    let key: String?

    init(_ action: ComposerAction, _ body: JSONObjectValue, account: String, chat: Int64) throws {
        var allowed = action.fields.union(["login_user_id", "topic_id"])
        if action.writes { allowed.insert("idempotency_key") }
        for field in body.keys where !allowed.contains(field) { throw APIError.invalidRequest(field, "unexpected field") }
        self.action = action
        self.body = body
        self.account = account
        self.chat = chat
        login = try ActionInput.id(body, "login_user_id")
        guard login > 0, login < 1 << 53, body["login_user_id"] == .id(login) else { throw APIError.invalidRequest("login_user_id", "invalid user") }
        topic = try ActionInput.optionalId(body, "topic_id")
        if let topic {
            guard topic > 0, topic <= Int32.max, body["topic_id"] == .id(topic) else { throw APIError.invalidRequest("topic_id", "invalid topic") }
        } else if action == .send { throw APIError.invalidRequest("topic_id", "required") }
        reply = try ActionInput.optionalId(body, "reply_to", message: true)
        if let reply, reply > Int32.max || body["reply_to"] != .id(reply) { throw APIError.invalidRequest("reply_to", "invalid message") }
        silent = try ActionInput.bool(body, "silent")
        sendAt = allowed.contains("send_at") ? try ActionInput.integer(body["send_at"], field: "send_at") : nil
        for field in ["id", "revision"] where allowed.contains(field) {
            guard let string = body[field]?.stringValue, !string.isEmpty else { throw APIError.invalidRequest(field, "required") }
        }
        if allowed.contains("text") {
            let text = try ActionInput.string(body, "text")
            guard !text.contains("\0") else { throw APIError.invalidRequest("text", "invalid character") }
            if action != .saveDraft || !text.isEmpty { try MessageSender.validate(text: text) }
        }
        if action.writes {
            let token = try ActionInput.string(body, "idempotency_key")
            guard (1...256).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw APIError.invalidRequest("idempotency_key", "expected a non-empty printable key")
            }
            key = "composer.v1." + Identifiers.hash(token)
        } else { key = nil }
    }

    var scope: JSONValue { [.string(account), .id(login), .id(chat), .id(topic)] }
    func digest(_ value: JSONValue) -> String {
        Identifiers.hash(JSONValue.array([scope, value]).serializedString())
    }

    var destination: JSONObject {
        var fields: JSONObject = ["chat_id": chat]
        if let topic { fields["topic_id"] = ["@type": "messageTopicForum", "forum_topic_id": topic] as JSONObject }
        return fields
    }

    var replyTarget: JSONObject? {
        reply.map { ["@type": "inputMessageReplyToMessage", "message_id": MessageId.toInternal($0)] }
    }

    func matchesTopic(_ message: JSONObject) -> Bool {
        guard let raw = message.object("topic_id") else { return topic == nil }
        if raw.type == "messageTopicThread" { return topic == nil }
        return topic != nil && raw.type == "messageTopicForum" && raw.int64("forum_topic_id") == topic
    }
}

extension AccountRuntime {
    public func composer(_ action: ComposerAction, _ body: JSONObjectValue, chat: Int64, as principal: Principal) async throws -> JSONValue {
        // Ordinary message grants don't authorize inspecting or replacing unsent content.
        guard principal.isAdmin else { throw APIError.adminOnly }
        let request = try ComposerRequest(action, body, account: id, chat: chat)
        var result = try await sender.compose(request, store: store)
        result["version"] = 1
        result["account_id"] = .string(id)
        result["login_user_id"] = .id(request.login)
        result["chat_id"] = .id(chat)
        result["action"] = .string(action.rawValue)
        if let topic = request.topic { result["topic_id"] = .id(topic) }
        return .object(result)
    }
}

extension Store {
    /// Reads and successful retries neither spend send budget nor reserve new keys.
    func composerReceipt(_ key: String, fingerprint: String) throws -> JSONObjectValue? {
        if let existing = try meta(key) {
            let record = try JSONValue.parse(existing)
            guard record["fingerprint"] == .string(fingerprint) else {
                throw APIError(status: 409, code: "idempotency_conflict", message: "The key belongs to another request.")
            }
            guard let result = record["result"]?.objectValue else {
                throw APIError(status: 409, code: "composer_pending", message: "Check Telegram for the outcome of this request.")
            }
            return result
        }
        return nil
    }

    /// Recheck on the store actor in case a different chat claimed this key
    /// while we checked the rate limit. Never release an uncertain write.
    func reserveComposer(_ key: String, fingerprint: String) throws {
        guard try composerReceipt(key, fingerprint: fingerprint) == nil else {
            throw APIError(status: 409, code: "composer_busy", message: "Retry to collect the existing receipt.")
        }
        try setMeta(key, JSONValue.object(["fingerprint": .string(fingerprint)]).serializedString())
    }

    func finishComposer(_ key: String, fingerprint: String, receipt: JSONObjectValue) throws {
        let record: JSONValue = ["fingerprint": .string(fingerprint), "result": .object(receipt)]
        try setMeta(key, record.serializedString())
    }
}

extension MessageSender {
    func verify(_ request: ComposerRequest, using client: any TDLibRequesting) async throws {
        try await checkAccess(.messagesSend, chats: [request.chat], as: .admin)
        let user = try await perform("getMe", [:], using: client)
        guard user.object.int64("id") == request.login else { throw ComposerAction.changed }
    }

    func compose(_ request: ComposerRequest, store: Store) async throws -> JSONObjectValue {
        var client = try await telegram.requireLive()
        if let host = client as? TelegramHost { client = try await host.currentClient() }
        try await verify(request, using: client)
        if request.action.writes, !composing.insert(request.chat).inserted {
            throw APIError(status: 409, code: "composer_busy", message: "Another change is in progress in this chat.")
        }
        defer { if request.action.writes { composing.remove(request.chat) } }
        let access = try await composerAccess(request, using: client)
        if request.action == .capabilities {
            try await verify(request, using: client)
            return ["actions": .array(access.actions.map { .string($0.rawValue) })]
        }
        guard access.actions.contains(request.action) else { throw ComposerAction.denied }
        guard let key = request.key else {
            let result: JSONObjectValue
            if request.action == .draft {
                result = ["draft": try await currentDraft(request, using: client)]
            } else {
                let rows = try await scheduled(request, using: client)
                result = ["messages": .array(rows.map(\.json))]
            }
            try await verify(request, using: client)
            return result
        }

        // The transport may switch between the HTTP header and the JSON field on retry.
        var payload = request.body
        payload["idempotency_key"] = nil
        let fingerprint = request.digest([.string(request.action.rawValue), .object(payload)])
        let stored: JSONObjectValue?
        do {
            stored = try await store.composerReceipt(key, fingerprint: fingerprint)
        } catch let error as APIError where error.code == "composer_pending" && request.action == .album {
            guard let receipt = recoverAlbum(request, key: key) else { throw error }
            try await verify(request, using: client)
            try await store.finishComposer(key, fingerprint: fingerprint, receipt: receipt)
            forgetAlbum(key, chatId: request.chat)
            return receipt
        }
        if var previous = stored {
            if request.action == .update {
                let current = try await currentSchedule(request, using: client)
                guard current.json["revision"] == previous["message"]?["revision"] else { throw ComposerAction.stale }
                try await verify(request, using: client)
                return ["message": current.json]
            }
            // The request already contains the original text for schedule and save.
            for field in ["draft", "message"] {
                if var row = previous[field]?.objectValue, let text = request.body["text"] {
                    row["text"] = text
                    previous[field] = .object(row)
                }
            }
            try await verify(request, using: client)
            return previous
        }
        _ = try await limitAndRequireLive(.admin)
        if let reply = request.reply { try await checkComposerReply(reply, request, using: client) }
        try await store.reserveComposer(key, fingerprint: fingerprint)
        let result: JSONObjectValue
        switch request.action {
        case .schedule, .album, .send:
            result = try await composerSend(request, using: client)
        case .update, .cancel:
            result = try await changeSchedule(request, using: client)
        case .saveDraft:
            result = try await saveDraft(request, using: client)
        default: throw ComposerAction.denied
        }
        try await verify(request, using: client)
        var receipt = result
        for field in ["draft", "message"] {
            if var row = result[field]?.objectValue {
                row["text"] = nil
                receipt[field] = .object(row)
            }
        }
        try await store.finishComposer(key, fingerprint: fingerprint, receipt: receipt)
        return result
    }
}
