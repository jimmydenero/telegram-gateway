import Foundation
import TDLibClient

/// TDLib returns a failedToAddMembers object both directly (addChatMember) and nested
/// inside createdBasicGroupChat. Missing or inconsistent results never imply success.
struct GroupInvitations {
    let outcome: JSONValue
    let members: JSONValue

    init(users: [Int64], response: JSONObject?) {
        let rows = response?.array("failed_to_add_members") as? [JSONObject]
        var failures: [Int64: JSONValue] = [:]
        for row in rows ?? [] {
            guard let id = row.int64("user_id"), users.contains(id) else { continue }
            failures[id] = [
                "user_id": .id(id), "outcome": "failed",
                "premium_would_allow_invite": .bool(row.bool("premium_would_allow_invite") == true),
                "premium_required_to_send_messages": .bool(row.bool("premium_required_to_send_messages") == true),
            ]
        }
        let complete = rows?.count == failures.count
        outcome = !complete ? "unknown" : failures.isEmpty ? "added" : failures.count == users.count ? "failed" : "partial"
        members = .array(users.map { id in
            failures[id] ?? ["user_id": .id(id), "outcome": complete ? "added" : "unknown"]
        })
    }
}

extension MessageSender {
    func createGroup(_ body: JSONObjectValue, me: Int64, tdlib: any TDLibRequesting,
                     store: Store, monitor: Monitor) async throws -> JSONObjectValue {
        let title = try GroupAction.title(body)
        guard let request = body["request_id"]?.stringValue, let uuid = UUID(uuidString: request) else {
            throw APIError.invalidRequest("request_id", "use a stable UUID for one creation")
        }
        guard let values = body["user_ids"]?.arrayValue, values.count <= 200 else {
            throw APIError.invalidRequest("user_ids", "expected up to 200 user ids")
        }
        let users = try values.map { try GroupAction.user($0, excluding: me) }
        guard Set(users).count == users.count else { throw APIError.invalidRequest("user_ids", "duplicates") }

        let key = "group.v1.\(uuid.uuidString)"
        let fingerprint = Identifiers.hash(JSONValue.array([.id(me), .string(title), .array(users.map { .id($0) })]).serializedString())
        let receipt: JSONValue
        let replayed: Bool
        if let previous = try await store.claimGroupCreation(key: key, fingerprint: fingerprint, now: clock.now) {
            receipt = previous
            replayed = true
        } else {
            replayed = false
            let result: JSONBox
            do {
                result = try await groupRequest("createNewBasicGroupChat", [
                    "title": title, "user_ids": users, "message_auto_delete_time": 0,
                ], using: tdlib)
            } catch let error as APIError where error.status == 429 {
                if let wait = error.details["retry_after"]?.doubleValue {
                    try await store.deferGroupCreation(key: key, fingerprint: fingerprint, until: clock.now.addingTimeInterval(wait))
                }
                throw error
            }
            guard result.object.type == "createdBasicGroupChat", let chat = result.object.int64("chat_id"),
                  chat < 0, chat > ChatIdArithmetic.zeroChannelId else { throw GroupPolicy.malformed }
            let invitations = GroupInvitations(users: users, response: result.object.object("failed_to_add_members"))
            receipt = [
                "chat_id": .id(chat), "outcome": "created", "invitation_outcome": users.isEmpty ? "none" : invitations.outcome,
                "members": invitations.members,
            ]
            try await store.recordGroupCreation(key: key, fingerprint: fingerprint, result: receipt, chat: chat, now: clock.now)
        }

        guard var response = receipt.objectValue else { throw GroupPolicy.malformed }
        let chat = try ActionInput.id(response, "chat_id")
        response["replayed"] = .bool(replayed)
        let monitored = try await store.effectiveMonitoredChatIds().contains(chat)
        // Creation is already confirmed. A temporary failure refreshing the chat must
        // still return the id and member outcomes and must never trigger a second create.
        let fallback = ChatInfo(id: chat, type: .basicGroup, title: title, username: nil, memberCount: nil, photo: nil)
        let info: ChatInfo
        do {
            let fresh = try await translator.chatInfo(chat, refresh: true)
            guard fresh.type == .basicGroup else { throw GroupPolicy.malformed }
            info = fresh
            response["refresh_pending"] = false
        } catch {
            info = try await store.chat(chat) ?? fallback
            if monitored { await translator.seedChatIfMissing(info) }
            response["refresh_pending"] = true
        }
        if monitored {
            try await store.upsertChat(info, now: clock.now)
            try await monitor.reconcileMonitored()
        }
        response["chat"] = info.json(isMonitored: monitored)
        return response
    }
}
