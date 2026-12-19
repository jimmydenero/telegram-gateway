import Foundation
import TDLibClient

/// The v1 group vocabulary. Creation has no existing chat to grant, so only the owner can do it.
public enum GroupAction: String, CaseIterable, Sendable {
    case createGroup, getGroup, updateGroup, inviteMember, removeMember, setMemberRole, leaveGroup

    var scope: Scope? {
        switch self {
        case .createGroup: nil
        case .getGroup: .groupsRead
        case .leaveGroup: .groupsLeave
        default: .groupsManage
        }
    }

    func allowed(for principal: Principal) -> Bool {
        principal.isAdmin || scope.map { principal.grant?.has($0) == true } == true
    }

    func validate(_ body: JSONObjectValue) throws {
        var fields: Set<String> = ["chat_id"]
        if self != .getGroup {
            guard body["confirm"]?.stringValue == rawValue else {
                throw APIError.invalidRequest("confirm", "must match the action being authorized")
            }
            fields.formUnion(["confirm", "telegram_user_id"])
        }
        switch self {
        case .createGroup:
            fields.remove("chat_id")
            fields.formUnion(["title", "user_ids", "request_id"])
        case .getGroup: fields.formUnion(["offset", "limit"])
        case .updateGroup:
            guard (body["title"] != nil) != (body["photo_base64"] != nil) else {
                throw APIError.invalidRequest("body", "change exactly one of title or photo_base64")
            }
            fields.formUnion(["title", "photo_base64"])
        case .inviteMember:
            guard (body["user_id"] != nil) != (body["create_link"] == true) else {
                throw APIError.invalidRequest("body", "give a user_id or request a link")
            }
            fields.insert(body["user_id"] == nil ? "create_link" : "user_id")
        case .removeMember: fields.insert("user_id")
        case .setMemberRole: fields.formUnion(["user_id", "role", "rights"])
        case .leaveGroup: break
        }
        for key in body.keys where !fields.contains(key) { throw APIError.invalidRequest(key, "unexpected field") }
    }

    static func title(_ body: JSONObjectValue) throws -> String {
        let title = try ActionInput.string(body, "title").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.unicodeScalars.count <= 128, !title.contains("\0") else {
            throw APIError.invalidRequest("title", "must contain 1 to 128 characters")
        }
        return title
    }

    static func user(_ value: JSONValue?, excluding me: Int64) throws -> Int64 {
        guard let text = value?.stringValue, let id = Int64(text), id > 0, id < 1 << 53, id != me else {
            throw APIError.invalidRequest("user_id", "expected another Telegram user's positive id string")
        }
        return id
    }
}

/// Only applicable group controls from the pinned schema. Never copy arbitrary rights or
/// chat member objects across the app boundary.
struct GroupPolicy: Sendable {
    static let denied = APIError(status: 403, code: "group_forbidden", message: "Telegram membership or rights do not allow this action.")
    static let unsupported = APIError(status: 400, code: "unsupported_group", message: "An active basic group or non-channel supergroup is required.")
    static let malformed = APIError(status: 502, code: "invalid_group_response", message: "Telegram returned incomplete group information.")
    static let adminRights = ["can_manage_chat", "can_change_info", "can_delete_messages", "can_invite_users",
                              "can_restrict_members", "can_pin_messages", "can_promote_members", "can_manage_video_chats",
                              "can_manage_topics", "can_manage_tags"]
    let basic: Bool
    let id: Int64
    let me: Int64
    let role: String
    let isMember: Bool
    let rights: [String]
    let actions: [GroupAction]
    let canCreateLink: Bool

    static func role(_ status: JSONObject) -> String {
        switch status.type {
        case "chatMemberStatusCreator": "owner"
        case "chatMemberStatusAdministrator": "admin"
        case "chatMemberStatusMember": "member"
        case "chatMemberStatusRestricted": "restricted"
        case "chatMemberStatusLeft": "left"
        case "chatMemberStatusBanned": "banned"
        default: "unknown"
        }
    }

    static func rights(_ status: JSONObject, defaults: JSONObject, basic: Bool) -> [String] {
        let role = role(status)
        if role == "owner" || (basic && role == "admin") { return ["all"] }
        if role == "admin" { return adminRights.filter { status.object("rights")?.bool($0) == true } }
        let permissions = role == "restricted" ? status.object("permissions") : defaults
        guard role == "member" || role == "restricted" else { return [] }
        return ["can_change_info", "can_invite_users"].filter { permissions?.bool($0) == true }
    }

    init(basic: Bool, id: Int64, me: Int64, group: JSONObject, defaults: JSONObject, principal: Principal) throws {
        guard group.int64("id") == id, let status = group.object("status") else { throw Self.malformed }
        if basic {
            guard group.bool("is_active") == true else { throw Self.unsupported }
        } else {
            guard group.bool("is_channel") == false, group.bool("is_direct_messages_group") != true,
                  group.bool("is_broadcast_group") != true else { throw Self.unsupported }
        }
        let role = Self.role(status)
        let rights = Self.rights(status, defaults: defaults, basic: basic)
        let active = ["member", "admin"].contains(role) ||
            (["restricted", "owner"].contains(role) && status.bool("is_member") == true)
        let admin = role == "admin" || role == "owner"
        func has(_ key: String) -> Bool { rights.contains("all") || rights.contains(key) }
        var actions: [GroupAction] = [.getGroup]
        if active {
            if has("can_change_info") { actions.append(.updateGroup) }
            if has("can_invite_users") { actions.append(.inviteMember) }
            if admin && has("can_restrict_members") { actions.append(.removeMember) }
            if role == "owner" || (!basic && admin && has("can_promote_members")) { actions.append(.setMemberRole) }
            if role != "owner" { actions.append(.leaveGroup) }
        }
        self.basic = basic
        self.id = id
        self.me = me
        self.role = role
        self.isMember = active
        self.rights = active ? rights : []
        self.actions = actions.filter { $0.allowed(for: principal) }
        self.canCreateLink = admin && self.actions.contains(.inviteMember)
    }

    func canRemove(_ user: Int64, _ status: JSONObject) -> Bool {
        guard actions.contains(.removeMember), user != me else { return false }
        return Self.role(status) == "member" || (Self.role(status) == "restricted" && status.bool("is_member") == true)
    }

    func canChangeRole(_ user: Int64, _ status: JSONObject) -> Bool {
        guard actions.contains(.setMemberRole), user != me else { return false }
        return Self.role(status) == "member" || (Self.role(status) == "admin" && status.bool("can_be_edited") == true)
    }

    /// Basic group promotions grant all applicable privileges. Require the caller to say so.
    /// Supergroup promotions grant only the selected rights, within the caller's own set.
    func newStatus(_ body: JSONObjectValue, user: Int64, current: JSONObject) throws -> JSONObject {
        guard canChangeRole(user, current) else { throw Self.denied }
        if body["role"] == "member", body["rights"] == nil, Self.role(current) == "admin" {
            return ["@type": "chatMemberStatusMember"]
        }
        guard body["role"] == "admin", Self.role(current) == "member",
              let requested = body["rights"]?.arrayValue, !requested.isEmpty else {
            throw APIError.invalidRequest("role", "promote a member with explicit rights or demote an admin")
        }
        var fields: JSONObject = ["@type": "chatAdministratorRights", "can_manage_chat": true]
        if basic {
            guard requested == ["all"] else { throw APIError.invalidRequest("rights", "basic groups require [\"all\"]") }
        } else {
            for value in requested {
                guard let key = value.stringValue, Self.adminRights.contains(key),
                      rights.contains("all") || rights.contains(key) else { throw Self.denied }
                fields[key] = true
            }
        }
        return ["@type": "chatMemberStatusAdministrator", "rights": fields]
    }
}
