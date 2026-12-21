import Foundation
import TDLibClient

struct ScheduledText: Sendable {
    let nativeId: Int64
    let json: JSONValue
    let reply: Int64?

    static func opaqueId(_ message: JSONObject, request: ComposerRequest) -> JSONValue? {
        guard let id = message.int64("id"), id > 0, id & 7 == 4 else { return nil }
        // Pinned td/telegram/MessageId.h: the date occupies the high bits and
        // changes on reschedule. Bits 3...20 identify the scheduled server row.
        let server = (id >> 3) & 0x3ffff
        guard server > 0 else { return nil }
        return .string(request.digest(["scheduled", .id(server)]))
    }

    init(_ message: JSONObject, request: ComposerRequest) throws {
        guard message.type == "message", message.int64("chat_id") == request.chat, request.matchesTopic(message),
              message.object("sending_state") == nil, message.bool("is_outgoing") == true,
              message.object("sender_id")?.type == "messageSenderUser",
              message.object("sender_id")?.int64("user_id") == request.login,
              !Translator.isProtected(message), message.object("forward_info") == nil,
              message.object("suggested_post_info") == nil, message.int64("media_album_id") ?? 0 == 0,
              let state = message.object("scheduling_state"), state.type == "messageSchedulingStateSendAtDate",
              state.int("repeat_period") == 0, let date = state.int("send_date"), date > 0,
              let content = message.object("content"), content.type == "messageText",
              let text = content.object("text")?.string("text"),
              let id = message.int64("id"), let opaque = Self.opaqueId(message, request: request) else { throw ComposerAction.unsupported }

        nativeId = id
        if let target = message.object("reply_to") {
            guard target.type == "messageReplyToMessage", target.int64("chat_id") == request.chat,
                  let internalId = target.int64("message_id"), internalId > 0,
                  MessageId.toInternal(MessageId.toPublic(internalId)) == internalId else { throw ComposerAction.unsupported }
            reply = MessageId.toPublic(internalId)
        } else { reply = nil }
        let revision = request.digest([.id(id), try JSONValue.convert(state), try JSONValue.convert(content),
                                       try JSONValue.convert(message.object("reply_to") ?? [:])])
        json = ["id": opaque, "send_at": .number(Double(date)), "text": .string(text), "revision": .string(revision)]
    }
}

extension MessageSender {
    /// At the pinned revision TDLib converts dates within ten seconds to "send now".
    /// Check its own clock as well as ours, after all other asynchronous preflight.
    func schedulingState(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> JSONBox {
        let option = try await perform("getOption", ["name": "unix_time"], using: client)
        guard option.object.type == "optionValueInteger", let remote = option.object.int("value"), remote > 0,
              let date = request.sendAt, date < Int32.max,
              Double(date) - max(Double(remote), clock.now.timeIntervalSince1970) >= 60,
              date - remote <= 367 * 86400 else {
            throw APIError.invalidRequest("send_at", "must be at least 01:00 ahead and within Telegram's scheduling window")
        }
        return JSONBox(["@type": "messageSchedulingStateSendAtDate", "send_date": date, "repeat_period": 0])
    }

    private func scheduledRows(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> [JSONBox] {
        let result = try await perform("getChatScheduledMessages", ["chat_id": request.chat], using: client)
        guard result.object.type == "messages", let rows = result.object["messages"] as? [JSONObject],
              rows.allSatisfy({ $0.int64("chat_id") == request.chat }) else { throw ComposerAction.unconfirmed }
        return rows.filter(request.matchesTopic).map(JSONBox.init)
    }

    func scheduled(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> [ScheduledText] {
        try await scheduledRows(request, using: client).map { try ScheduledText($0.object, request: request) }
    }

    func currentSchedule(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> ScheduledText {
        // Unrelated schedules may be media or repeats. Validate the unique target
        // only after resolving its scoped id, including any ambiguous copies.
        let matches = try await scheduledRows(request, using: client).filter {
            ScheduledText.opaqueId($0.object, request: request) == request.body["id"]
        }
        guard matches.count == 1, let row = matches.first else { throw ComposerAction.stale }
        return try ScheduledText(row.object, request: request)
    }

    func changeSchedule(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> JSONObjectValue {
        let row = try await currentSchedule(request, using: client)
        guard row.json["revision"] == request.body["revision"] else { throw ComposerAction.stale }
        let properties = try await perform("getMessageProperties", ["chat_id": request.chat, "message_id": row.nativeId], using: client)
        let cancel = request.action == .cancel
        let permission = cancel ? "can_be_deleted_for_all_users" : "can_edit_scheduling_state"
        guard properties.object.type == "messageProperties", properties.object.bool(permission) == true else { throw ComposerAction.denied }
        try await verifyWrite(request, using: client)
        let latest = try await currentSchedule(request, using: client)
        guard latest.json["revision"] == row.json["revision"] else { throw ComposerAction.stale }
        if cancel {
            let result = try await perform("deleteMessages", [
                "chat_id": request.chat, "message_ids": [row.nativeId], "revoke": true,
            ], using: client)
            guard result.object.type == "ok", let id = row.json["id"] else { throw ComposerAction.unconfirmed }
            return ["cancelled_id": id]
        }
        let state = try await schedulingState(request, using: client)
        let result = try await perform("editMessageSchedulingState", [
            "chat_id": request.chat, "message_id": row.nativeId, "scheduling_state": state.object,
        ], using: client)
        guard result.object.type == "ok" else { throw ComposerAction.unconfirmed }
        let fresh = try await currentSchedule(request, using: client)
        guard fresh.json["send_at"] == request.body["send_at"], fresh.json["text"] == row.json["text"],
              fresh.reply == row.reply else { throw ComposerAction.unconfirmed }
        return ["message": fresh.json]
    }
}
