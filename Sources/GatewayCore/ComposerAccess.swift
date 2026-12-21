import Foundation
import TDLibClient

struct ComposerAccess: Sendable {
    var actions: [ComposerAction] = []
    var media: Set<String> = []
}

extension MessageSender {
    func composerChat(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> JSONBox? {
        let raw = try await perform("getChat", ["chat_id": request.chat], using: client)
        let info = raw.object
        guard info.type == "chat", info.int64("id") == request.chat,
              let protection = info["has_protected_content"], (try? JSONValue.convert(protection)) == false,
              info.object("block_list") == nil else { return nil }
        if let sender = info.object("message_sender_id"),
           sender.type != "messageSenderUser" || sender.int64("user_id") != request.login { return nil }
        return raw
    }

    func composerTopic(_ topic: Int64, chat: Int64, using client: any TDLibRequesting) async throws -> JSONBox? {
        let source = try await perform("getForumTopic", ["chat_id": chat, "forum_topic_id": topic], using: client)
        guard source.object.type == "forumTopic", let details = source.object.object("info"), details.int64("chat_id") == chat,
              details.int64("forum_topic_id") == topic, details.bool("is_closed") == false,
              details.bool("is_hidden") == false else { return nil }
        return source
    }

    func composerAccess(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> ComposerAccess {
        let chat = request.chat
        let denied = ComposerAccess()
        guard let raw = try await composerChat(request, using: client),
              let type = raw.object.object("type") else { return denied }
        let info = raw.object
        var permissions = info.object("permissions") ?? [:]
        var privileged = false
        var forum = false
        switch type.type {
        case "chatTypePrivate":
            guard chat > 0, type.int64("user_id") == chat, chat != request.login else { return denied }
            let check = try await perform("canSendMessageToUser", ["user_id": chat, "only_local": false], using: client)
            guard check.object.type == "canSendMessageToUserResultOk" else { return denied }
            privileged = true
        case "chatTypeBasicGroup", "chatTypeSupergroup":
            let basic = type.type == "chatTypeBasicGroup"
            let field = basic ? "basic_group_id" : "supergroup_id"
            guard let id = type.int64(field), id > 0, id < 1 << 53,
                  basic || type.bool("is_channel") == false,
                  chat == (basic ? -id : ChatIdArithmetic.chatId(supergroupId: id)) else { return denied }
            let group = try await perform(basic ? "getBasicGroup" : "getSupergroup", [field: id], using: client)
            guard let policy = try? GroupPolicy(basic: basic, id: id, me: request.login, group: group.object,
                                                defaults: permissions, principal: .admin),
                  policy.isMember, group.object.int64("paid_message_star_count") ?? 0 == 0 else { return denied }
            privileged = policy.role == "admin" || policy.role == "owner"
            if policy.role == "restricted" { permissions = group.object.object("status")?.object("permissions") ?? [:] }
            forum = group.object.bool("is_forum") == true
        default: return denied
        }

        if let topic = request.topic {
            guard forum, try await composerTopic(topic, chat: chat, using: client) != nil else { return denied }
        } else if forum { return denied } // Never let Telegram choose the general topic implicitly.

        var access = ComposerAccess()
        if privileged || permissions.bool("can_send_basic_messages") == true {
            access.actions = [.list, .schedule, .update, .cancel, .draft, .saveDraft]
            if forum { access.actions.append(.send) }
        }
        if privileged || permissions.bool("can_send_photos") == true { access.media.insert("photo") }
        if privileged || permissions.bool("can_send_videos") == true { access.media.insert("video") }
        if !access.media.isEmpty, uploadDirectory != nil { access.actions.append(.album) }
        return access
    }

    /// File preparation and message lookups can take time. Re-read destination
    /// policy before committing to a Telegram write.
    func verifyWrite(_ request: ComposerRequest, media: Set<String> = [], using client: any TDLibRequesting) async throws {
        let access = try await composerAccess(request, using: client)
        guard access.actions.contains(request.action), media.isSubset(of: access.media) else { throw ComposerAction.denied }
        try await verify(request, using: client)
        // TDLib may silently drop a missing reply. Check again after file staging
        // and rights lookups, before the final draft comparison or clock check.
        if let reply = request.reply { try await checkComposerReply(reply, request, using: client) }
    }

    func checkComposerReply(_ id: Int64, _ request: ComposerRequest, using client: any TDLibRequesting) async throws {
        let fields: JSONObject = ["chat_id": request.chat, "message_id": MessageId.toInternal(id)]
        let target: JSONBox
        do { target = try await client.request("getMessage", fields) }
        catch let error as TDLibError {
            if error.code == 404 || error.code == 400 { throw APIError.replyTargetNotFound(chatId: request.chat, messageId: id) }
            throw Self.apiError(code: error.code, message: error.message)
        }
        let message = target.object
        guard message.int64("id") == MessageId.toInternal(id), message.int64("chat_id") == request.chat,
              message.object("sending_state") == nil, message.object("scheduling_state") == nil,
              request.matchesTopic(message), !Translator.isProtected(message) else { throw ComposerAction.denied }
        let properties = try await perform("getMessageProperties", fields, using: client)
        guard properties.object.type == "messageProperties", properties.object.bool("can_be_replied") == true else { throw ComposerAction.denied }
    }
}
