import Foundation
import TDLibClient

/// The gateway operations are deliberately distinct from TDLib's deleteChat (which can
/// destroy a group). Only deleteChatHistory and deleteMessages are possible here.
public enum DeletionOperation: String, Sendable, CaseIterable {
    case clearHistory, deleteChat, deleteMessages
}

enum DeletionScope: String, Sendable {
    case me = "self"
    case both
}

struct DeletionTarget: Sendable, Equatable {
    let chat: Int64
    let operation: DeletionOperation
    let scope: DeletionScope
    let ids: [Int64] // TDLib ids, validated and sorted

    init(_ body: JSONObjectValue, chat: Int64, executing: DeletionOperation? = nil) throws {
        guard let operation = body["operation"]?.stringValue.flatMap(DeletionOperation.init(rawValue:)),
              executing == nil || operation == executing else {
            throw APIError.invalidRequest("operation", "must match the requested operation")
        }
        guard let scope = body["scope"]?.stringValue.flatMap(DeletionScope.init(rawValue:)) else {
            throw APIError.invalidRequest("scope", "choose self or both")
        }
        var fields = Set(["operation", "scope"])
        if executing != nil { fields.insert("confirmation") }
        if operation == .deleteMessages { fields.insert("message_ids") }
        guard Set(body.keys) == fields else { throw APIError.invalidRequest("body", "missing or conflicting deletion fields") }
        self.chat = chat
        self.operation = operation
        self.scope = scope
        self.ids = operation == .deleteMessages ? try ActionInput.ids(body) : []
    }

    var request: JSONBox {
        var fields: JSONObject = ["chat_id": chat, "revoke": scope == .both]
        if operation == .deleteMessages {
            fields["@type"] = "deleteMessages"
            fields["message_ids"] = ids
        } else {
            fields["@type"] = "deleteChatHistory"
            fields["remove_from_chat_list"] = operation == .deleteChat
        }
        return JSONBox(fields)
    }

    var json: JSONObjectValue {
        var result: JSONObjectValue = [
            "version": 1, "chat_id": .id(chat), "operation": .string(operation.rawValue), "scope": .string(scope.rawValue)
        ]
        if !ids.isEmpty { result["message_ids"] = .array(ids.map { .id(MessageId.toPublic($0)) }) }
        return result
    }
}

struct DeletionRights: Equatable, Sendable {
    let me: Bool
    let both: Bool

    init(_ object: JSONObject) throws {
        guard let me = object.bool("can_be_deleted_only_for_self"),
              let both = object.bool("can_be_deleted_for_all_users") else { throw DeletionSnapshot.unsupported }
        self.me = me
        self.both = both
    }

    func permits(_ scope: DeletionScope) -> Bool { scope == .me ? me : both }
    var json: JSONValue { ["self": .bool(me), "both": .bool(both)] }
}

struct DeletionItem: Equatable, Sendable {
    let id: Int64
    let outgoing: Bool
    let editDate: Int
    let rights: DeletionRights

    var json: JSONValue {
        ["id": .id(MessageId.toPublic(id)), "outgoing": .bool(outgoing), "rights": rights.json]
    }
}

/// An immutable preview. Provider rights, gateway safeguards and the caller's grants
/// are independent. A single denied id prevents submission of the entire selection.
struct DeletionSnapshot: Equatable, Sendable {
    static let unsupported = APIError(status: 501, code: "deletion_unsupported", message: "This client cannot establish deletion rights.")
    static let stale = APIError(status: 409, code: "stale_confirmation", message: "Check the current chat and confirm again.")

    static func currentUser(using client: any TDLibRequesting) async throws -> Int64 {
        let me = try await client.request("getMe")
        guard me.object.type == "user", let id = me.object.int64("id"), id > 0 else { throw unsupported }
        return id
    }

    let user: Int64
    let type: ChatType
    let last: Int64
    let lastEdit: Int
    let revision: UInt64
    let rights: DeletionRights
    let items: [DeletionItem]

    func requiredScopes(_ target: DeletionTarget) -> Set<Scope> {
        var result: Set<Scope> = [.historyRead]
        if target.scope == .both { result.insert(.deleteBoth) }
        switch target.operation {
        case .clearHistory: result.insert(.historyClear)
        case .deleteChat: result.insert(.chatsDelete)
        case .deleteMessages:
            if items.count > 1 { result.insert(.deleteMultiple) }
            for item in items { result.insert(item.outgoing ? .deleteOutgoing : .deleteIncoming) }
        }
        return result
    }

    func permits(_ target: DeletionTarget) -> Bool {
        if target.scope == .both && (type != .private || target.chat == user) { return false }
        switch target.operation {
        case .deleteChat: return type == .private && rights.permits(target.scope)
        case .clearHistory: return type != .channel && rights.permits(target.scope)
        case .deleteMessages:
            // TDLib always revokes selected messages in supergroups and channels.
            guard type == .private || type == .basicGroup else { return false }
            return !items.isEmpty && items.map(\.id) == target.ids && items.allSatisfy { $0.rights.permits(target.scope) }
        }
    }
}
