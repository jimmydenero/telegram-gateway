import Foundation
import TDLibClient

extension ComposerRequest {
    /// Reject drafts with formatting or metadata that a plain-text round trip
    /// would discard, including external replies, quotes and media drafts.
    func draft(_ source: JSONObject) throws -> JSONValue {
        if source["draft_message"] == nil || source["draft_message"] is NSNull {
            return ["text": "", "revision": .string(digest(["draft", .null]))]
        }
        guard let draft = source.object("draft_message"), draft.type == "draftMessage",
              draft.int64("effect_id") ?? 0 == 0, draft.object("suggested_post_info") == nil,
              let content = draft.object("content"), content.type == "draftMessageContentText",
              content.object("link_preview_options") == nil,
              let formatted = content.object("text"), let text = formatted.string("text"),
              formatted.array("entities")?.isEmpty == true else { throw ComposerAction.unsupported }
        var value: JSONObjectValue = ["text": .string(text), "revision": .string(digest(["draft", try JSONValue.convert(draft)]))]
        if let reply = draft.object("reply_to") {
            guard reply.type == "inputMessageReplyToMessage", reply.object("quote") == nil,
                  reply.int("checklist_task_id") ?? 0 == 0, reply.string("poll_option_id") ?? "" == "",
                  let id = reply.int64("message_id"), id > 0, MessageId.toInternal(MessageId.toPublic(id)) == id else {
                throw ComposerAction.unsupported
            }
            value["reply_to"] = .id(MessageId.toPublic(id))
        }
        return .object(value)
    }
}

extension MessageSender {
    /// Access checks may wait on Telegram while another device changes the draft.
    /// Always take the snapshot after those checks, from the exact destination.
    func currentDraft(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> JSONValue {
        let source: JSONBox?
        if let topic = request.topic {
            source = try await composerTopic(topic, chat: request.chat, using: client)
        } else {
            source = try await composerChat(request, using: client)
        }
        guard let source else { throw ComposerAction.denied }
        return try request.draft(source.object)
    }

    func saveDraft(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> JSONObjectValue {
        let text = try ActionInput.string(request.body, "text")
        var fields = request.destination
        if text.isEmpty && request.reply == nil {
            fields["draft_message"] = NSNull()
        } else {
            let content: JSONObject = [
                "@type": "draftMessageContentText", "text": try ActionInput.formatted(text, entities: nil, limit: Self.maxTextLength),
            ]
            var draft: JSONObject = ["@type": "draftMessage", "content": content]
            draft["reply_to"] = request.replyTarget
            fields["draft_message"] = draft
        }
        try await verifyWrite(request, using: client)
        let current = try await currentDraft(request, using: client)
        guard current["revision"] == request.body["revision"] else { throw ComposerAction.stale }
        let result = try await perform("setChatDraftMessage", fields, using: client)
        guard result.object.type == "ok" else { throw ComposerAction.unconfirmed }
        let fresh = try await composerAccess(request, using: client)
        guard fresh.actions.contains(.draft) else { throw ComposerAction.denied }
        let saved = try await currentDraft(request, using: client)
        guard saved["text"] == request.body["text"], saved["reply_to"] == request.body["reply_to"] else { throw ComposerAction.unconfirmed }
        return ["draft": saved]
    }
}
