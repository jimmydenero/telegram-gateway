import Foundation
import TDLibClient

extension AccountRuntime {
    public func groupCapabilities(as principal: Principal) async throws -> JSONValue {
        let actions = GroupAction.allCases.filter { $0.allowed(for: principal) }
        var result: JSONObjectValue = [
            "version": 1, "account_id": .string(id),
            "actions": .array(actions.map { .string($0.rawValue) }),
        ]
        if !actions.isEmpty {
            let tdlib = try await telegram.requireLive()
            result["telegram_user_id"] = .id(try await sender.groupIdentity(tdlib))
        }
        return .object(result)
    }

    public func group(_ action: GroupAction, _ body: JSONObjectValue, as principal: Principal) async throws -> JSONValue {
        var result = try await sender.group(action, body, as: principal, store: store, monitor: monitor)
        result["account_id"] = .string(id)
        result["version"] = 1
        return .object(result)
    }
}

extension MessageSender {
    func groupIdentity(_ tdlib: any TDLibRequesting) async throws -> Int64 {
        let user = try await groupRequest("getMe", [:], using: tdlib)
        guard let id = user.object.int64("id"), id > 0 else { throw GroupPolicy.malformed }
        return id
    }

    func groupRequest(_ name: String, _ fields: JSONObject, using tdlib: any TDLibRequesting) async throws -> JSONBox {
        var request = fields
        request["@type"] = name
        do { return try await tdlib.request(JSONBox(request)) }
        catch let error as TDLibError {
            if let wait = APIError.floodWait(code: error.code, message: error.message) { throw wait }
            if error.code == 403 || error.message == "CHAT_ADMIN_REQUIRED" { throw GroupPolicy.denied }
            throw APIError(status: 502, code: "group_request_failed", message: "Telegram refused the group request.",
                           details: ["telegram_code": .number(Double(error.code)), "reason": .string(error.message)])
        }
    }

    func group(_ action: GroupAction, _ body: JSONObjectValue, as principal: Principal,
               store: Store, monitor: Monitor) async throws -> JSONObjectValue {
        try action.validate(body)
        let chat = action == .createGroup ? nil : try ActionInput.id(body, "chat_id")
        if let scope = action.scope, let chat {
            try await checkAccess(scope, chats: [chat], as: principal)
        } else if !principal.isAdmin { throw APIError.adminOnly }

        var tdlib = action == .getGroup ? try await telegram.requireLive() : try await limitAndRequireLive(principal)
        if let host = tdlib as? TelegramHost { tdlib = try await host.currentClient() }
        let me = try await groupIdentity(tdlib)
        var result: JSONObjectValue
        if action != .getGroup, body["telegram_user_id"] != .id(me) {
            throw APIError(status: 409, code: "group_account_changed", message: "Check the signed-in Telegram user before confirming.")
        }
        if let chat, let scope = action.scope {
            let raw = try await groupRequest("getChat", ["chat_id": chat], using: tdlib)
            let policy = try await groupPolicy(chat, raw: raw, me: me, principal: principal, tdlib: tdlib)
            guard policy.actions.contains(action) else { throw GroupPolicy.denied }
            if action == .getGroup {
                result = try await groupDetails(body, chat: chat, raw: raw, policy: policy, tdlib: tdlib)
                try await checkAccess(scope, chats: [chat], as: principal)
            } else {
                result = try await changeGroup(action, body, chat: chat, policy: policy, principal: principal, tdlib: tdlib)
                // A failed refresh after an acknowledged mutation is not a reason to repeat it.
                do {
                    try await monitor.refreshGroup(chat, membershipChanged: action != .updateGroup)
                    result["refresh_pending"] = false
                } catch { result["refresh_pending"] = true }
            }
            result["chat_id"] = .id(chat)
        } else {
            result = try await createGroup(body, me: me, tdlib: tdlib, store: store, monitor: monitor)
        }
        result["telegram_user_id"] = .id(me)
        return result
    }

    private func groupPolicy(_ chat: Int64, raw: JSONBox, me: Int64, principal: Principal,
                             tdlib: any TDLibRequesting) async throws -> GroupPolicy {
        guard raw.object.int64("id") == chat, let type = raw.object.object("type") else { throw GroupPolicy.malformed }
        let basic = type.type == "chatTypeBasicGroup"
        let key = basic ? "basic_group_id" : "supergroup_id"
        guard basic || (type.type == "chatTypeSupergroup" && type.bool("is_channel") == false),
              let id = type.int64(key), id > 0, id < 1 << 53,
              chat == (basic ? ChatIdArithmetic.chatId(basicGroupId: id) : ChatIdArithmetic.chatId(supergroupId: id))
        else { throw GroupPolicy.unsupported }
        let group = try await groupRequest(basic ? "getBasicGroup" : "getSupergroup", [key: id], using: tdlib)
        return try GroupPolicy(basic: basic, id: id, me: me, group: group.object,
                               defaults: raw.object.object("permissions") ?? [:], principal: principal)
    }

    private func changeGroup(_ action: GroupAction, _ body: JSONObjectValue, chat: Int64, policy: GroupPolicy,
                             principal: Principal, tdlib: any TDLibRequesting) async throws -> JSONObjectValue {
        let name: String
        var fields: JSONObject = ["chat_id": chat]
        var result: JSONObjectValue = [:]
        var upload: URL?
        defer { if let upload { try? FileManager.default.removeItem(at: upload) } }
        switch action {
        case .updateGroup:
            if body["title"] != nil {
                name = "setChatTitle"
                fields["title"] = try GroupAction.title(body)
            } else {
                name = "setChatPhoto"
                if body["photo_base64"] == .null {
                    fields["photo"] = NSNull()
                } else {
                    guard let base64 = body["photo_base64"]?.stringValue, let data = Data(base64Encoded: base64),
                          data.count <= ActionInput.maxMediaBytes, data.starts(with: [0xff, 0xd8, 0xff]) else {
                        throw APIError.invalidRequest("photo_base64", "expected a JPEG up to 20 MiB")
                    }
                    guard let uploadDirectory else { throw APIError.internalError("Upload directory is not configured") }
                    let directory = uploadDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    upload = directory
                    let file = directory.appendingPathComponent("group.jpg")
                    try data.write(to: file)
                    fields["photo"] = ["@type": "inputChatPhotoStatic", "photo": ["@type": "inputFileLocal", "path": file.path]] as JSONObject
                }
            }
            result["outcome"] = "updated"
        case .inviteMember:
            if body["create_link"] == true {
                guard policy.canCreateLink else { throw GroupPolicy.denied }
                name = "createChatInviteLink"
                fields["name"] = ""
                fields["expiration_date"] = 0
                fields["member_limit"] = 1
                fields["creates_join_request"] = false
            } else {
                name = "addChatMember"
                let user = try GroupAction.user(body["user_id"], excluding: policy.me)
                fields["user_id"] = user
                fields["forward_limit"] = 0
            }
        case .removeMember, .setMemberRole:
            let user = try GroupAction.user(body["user_id"], excluding: policy.me)
            fields["member_id"] = ["@type": "messageSenderUser", "user_id": user] as JSONObject
            let target = try await groupRequest("getChatMember", fields, using: tdlib)
            guard let member = target.object.object("member_id"), member.type == "messageSenderUser",
                  member.int64("user_id") == user, let current = target.object.object("status") else { throw GroupPolicy.malformed }
            name = "setChatMemberStatus"
            if action == .removeMember {
                guard policy.canRemove(user, current) else { throw GroupPolicy.denied }
                fields["status"] = ["@type": "chatMemberStatusLeft"]
                result["outcome"] = "removed"
            } else {
                fields["status"] = try policy.newStatus(body, user: user, current: current)
                result["outcome"] = "role_changed"
                result["role"] = body["role"]
            }
            result["user_id"] = .id(user)
        case .leaveGroup:
            name = "leaveChat"
            result["outcome"] = "left"
        case .createGroup, .getGroup: throw GroupPolicy.denied
        }
        guard let scope = action.scope else { throw GroupPolicy.denied }
        try await checkAccess(scope, chats: [chat], as: principal)
        let reply = try await groupRequest(name, fields, using: tdlib)
        if name == "addChatMember", let user = fields.int64("user_id") {
            let invitations = GroupInvitations(users: [user], response: reply.object)
            return ["outcome": invitations.outcome, "members": invitations.members]
        }
        if name == "createChatInviteLink" {
            guard let url = reply.object.string("invite_link"), !url.isEmpty else { throw GroupPolicy.malformed }
            return ["outcome": "link_created", "invite_link": .string(url)]
        }
        guard reply.object.type == "ok" else { throw GroupPolicy.malformed }
        return result
    }
}
