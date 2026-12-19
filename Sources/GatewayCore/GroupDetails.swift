import Foundation
import TDLibClient

extension MessageSender {
    func groupDetails(_ body: JSONObjectValue, chat: Int64, raw: JSONBox, policy: GroupPolicy,
                      tdlib: any TDLibRequesting) async throws -> JSONObjectValue {
        let offset = try ActionInput.integer(body["offset"] ?? 0, field: "offset")
        let limit = try ActionInput.integer(body["limit"] ?? 50, field: "limit", max: 200)
        guard limit > 0 else { throw APIError.invalidRequest("limit", "expected 1 to 200") }
        let info = try await translator.chatInfo(chat, refresh: true)
        guard info.type == (policy.basic ? .basicGroup : .supergroup) else { throw GroupPolicy.unsupported }
        var result: JSONObjectValue = [
            "outcome": "details", "chat": info.json(isMonitored: true, includeUser: false),
            "role": .string(policy.role), "is_member": .bool(policy.isMember), "rights": .array(policy.rights.map(JSONValue.string)),
            "actions": .array(policy.actions.map { .string($0.rawValue) }),
            "can_create_link": .bool(policy.canCreateLink), "members_visible": false, "members_limited": false,
            "members": [], "next_offset": .null,
        ]
        guard policy.isMember else { return result }
        let rows: [JSONObject]
        let more: Bool
        if policy.basic {
            let full = try await groupRequest("getBasicGroupFullInfo", ["basic_group_id": policy.id], using: tdlib)
            guard let list = full.object.array("members") as? [JSONObject] else { throw GroupPolicy.malformed }
            rows = Array(list.dropFirst(offset).prefix(limit))
            more = offset + rows.count < list.count
        } else {
            let full = try await groupRequest("getSupergroupFullInfo", ["supergroup_id": policy.id], using: tdlib)
            guard full.object.bool("can_get_members") == true else { return result }
            if full.object.bool("has_hidden_members") == true && !["admin", "owner"].contains(policy.role) {
                result["members_limited"] = true
            }
            let page = try await groupRequest("getSupergroupMembers", [
                "supergroup_id": policy.id, "offset": offset, "limit": limit,
            ], using: tdlib)
            guard let list = page.object.array("members") as? [JSONObject] else { throw GroupPolicy.malformed }
            rows = list
            more = !rows.isEmpty && (rows.count == limit || offset + rows.count < (page.object.int("total_count") ?? 0))
        }

        var members: [JSONValue] = []
        for row in rows {
            guard let member = row.object("member_id"), let status = row.object("status") else { throw GroupPolicy.malformed }
            let rights = GroupPolicy.rights(status, defaults: raw.object.object("permissions") ?? [:], basic: policy.basic)
            var item: JSONObjectValue = ["role": .string(GroupPolicy.role(status)), "rights": .array(rights.map(JSONValue.string))]
            if member.type == "messageSenderUser", let user = member.int64("user_id") {
                item["user_id"] = .id(user)
                item["display_name"] = .string(try await translator.user(user).displayName)
                item["can_remove"] = .bool(policy.canRemove(user, status))
                item["can_change_role"] = .bool(policy.canChangeRole(user, status))
            } else if member.type == "messageSenderChat", let id = member.int64("chat_id") {
                item["chat_id"] = .id(id)
                item["can_remove"] = false
                item["can_change_role"] = false
            } else { throw GroupPolicy.malformed }
            members.append(.object(item))
        }
        result["members_visible"] = true
        result["members"] = .array(members)
        if more { result["next_offset"] = .number(Double(offset + rows.count)) }
        return result
    }
}
