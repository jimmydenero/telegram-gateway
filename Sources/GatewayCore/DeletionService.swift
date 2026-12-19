import Foundation
import TDLibClient

/// One instance per account runtime. An opaque ticket can be redeemed once, by the
/// same principal and only against the same Telegram user and unchanged snapshot.
public actor DeletionService {
    private let account: String
    private let sender: MessageSender
    private let monitor: Monitor
    private struct Ticket {
        let principal: String
        let target: DeletionTarget
        let snapshot: DeletionSnapshot
        let session: Monitor.Session
        let expires: Date
    }
    private var tickets = BoundedMemo<String, Ticket>(capacity: 512)
    private var busy = Set<Int64>()

    init(account: String, sender: MessageSender, monitor: Monitor) {
        self.account = account
        self.sender = sender
        self.monitor = monitor
    }

    public func getDeletionOptions(_ body: JSONObjectValue, chat: Int64, as principal: Principal) async throws -> JSONValue {
        let target = try DeletionTarget(body, chat: chat)
        let (client, grant) = try await checkedClient(chat, principal)
        let session = await monitor.deletionSession(using: client)
        let snapshot = try await inspect(target, using: client, grant: grant)
        let required = snapshot.requiredScopes(target)
        let fresh = try await checkedGrant(chat, principal)
        let missing = required.filter { fresh.grant?.has($0) == false }.sorted()
        let allowed = missing.isEmpty && snapshot.permits(target)
        var result = target.json
        result["account_id"] = .string(account)
        result["chat_type"] = .string(snapshot.type.rawValue)
        result["last_message_id"] = .id(MessageId.toPublic(snapshot.last))
        result["history_rights"] = snapshot.rights.json
        result["messages"] = .array(snapshot.items.map(\.json))
        result["missing_scopes"] = .array(missing.map { .string($0.rawValue) })
        result["allowed"] = .bool(allowed)
        if allowed {
            let token = Identifiers.requestId()
            let expires = sender.clock.now.addingTimeInterval(60)
            tickets[token] = Ticket(principal: principal.rateLimitKey, target: target, snapshot: snapshot,
                                    session: session, expires: expires)
            result["confirmation"] = .string(token)
            result["expires_at"] = .date(expires)
        }
        return .object(result)
    }

    public func clearHistory(_ body: JSONObjectValue, chat: Int64, as principal: Principal) async throws -> JSONValue {
        try await execute(.clearHistory, body, chat, principal)
    }

    public func deleteChat(_ body: JSONObjectValue, chat: Int64, as principal: Principal) async throws -> JSONValue {
        try await execute(.deleteChat, body, chat, principal)
    }

    public func deleteMessages(_ body: JSONObjectValue, chat: Int64, as principal: Principal) async throws -> JSONValue {
        try await execute(.deleteMessages, body, chat, principal)
    }

    private func execute(_ operation: DeletionOperation, _ body: JSONObjectValue, _ chat: Int64, _ principal: Principal) async throws -> JSONValue {
        let target = try DeletionTarget(body, chat: chat, executing: operation)
        let token = try ActionInput.string(body, "confirmation")
        guard let ticket = tickets[token], ticket.target == target, ticket.principal == principal.rateLimitKey,
              ticket.expires > sender.clock.now, busy.insert(chat).inserted else { throw DeletionSnapshot.stale }
        // Consume before the first suspension. Neither a lost reply nor a restart can replay it.
        tickets[token] = nil
        defer { busy.remove(chat) }
        let (client, grant) = try await checkedClient(chat, principal)
        let session = await monitor.deletionSession(using: client)
        guard session == ticket.session else { throw DeletionSnapshot.stale }
        let snapshot = try await inspect(target, using: client, grant: grant)
        guard snapshot == ticket.snapshot, snapshot.permits(target) else { throw DeletionSnapshot.stale }
        let fresh = try await checkedGrant(chat, principal)
        for scope in snapshot.requiredScopes(target) { try await sender.grants.require(scope, fresh) }
        guard await monitor.historyRevision(chat) == snapshot.revision,
              await monitor.deletionSession(using: client) == session,
              sender.clock.now < ticket.expires else { throw DeletionSnapshot.stale }
        try Task.checkCancellation()

        let reply: JSONBox
        do {
            reply = try await client.request(target.request)
        } catch let error as TDLibError {
            guard error.code < 500 else { throw Self.unknown }
            if let wait = APIError.floodWait(code: error.code, message: error.message) { throw wait }
            throw APIError(status: 502, code: "deletion_refused", message: "Telegram refused the deletion.",
                           details: ["telegram_code": .number(Double(error.code))])
        } catch {
            throw Self.unknown
        }
        guard reply.object.type == "ok" else { throw Self.unknown }
        var result = target.json
        result["account_id"] = .string(account)
        result["acknowledged"] = true
        result["last_message_id"] = .id(MessageId.toPublic(snapshot.last))
        do {
            try await monitor.reconcileDeletion(target, through: snapshot.last, using: client, session: session)
            result["outcome"] = "acknowledged"
        } catch {
            // The request already succeeded. A failed local refresh must never invite resubmission.
            result["outcome"] = "partial"
        }
        return .object(result)
    }

    private static let unknown = APIError(status: 502, code: "deletion_unknown", message: "No reliable acknowledgement. Refresh before taking any further action.")

    private func checkedGrant(_ chat: Int64, _ principal: Principal) async throws -> Principal {
        let grants = sender.grants
        var fresh = principal
        if let grant = principal.grant {
            guard let current = try await grants.grant(grant.id), current.tokenHash == grant.tokenHash else { throw APIError.invalidToken }
            if let revoked = current.revokedAt { throw APIError.tokenRevoked(at: revoked) }
            fresh = .app(current)
        }
        try await grants.require(.historyRead, fresh)
        try await grants.requireChat(chat, fresh)
        return fresh
    }

    private func checkedClient(_ chat: Int64, _ principal: Principal) async throws -> (any TDLibRequesting, Grant?) {
        let fresh = try await checkedGrant(chat, principal)
        let client = try await sender.limitAndRequireLive(principal)
        guard await sender.telegram.connectionState() == .ready else { throw DeletionSnapshot.stale }
        // Pin the actual client. A host is a forwarding proxy that can switch logins
        // between getMe and the destructive call.
        if let host = client as? TelegramHost { return (try await host.deletionClient(), fresh.grant) }
        return (client, fresh.grant)
    }

    private func inspect(_ target: DeletionTarget, using client: any TDLibRequesting, grant: Grant?) async throws -> DeletionSnapshot {
        do {
            return try await readSnapshot(target, using: client, grant: grant)
        } catch let error as TDLibError {
            if let wait = APIError.floodWait(code: error.code, message: error.message) { throw wait }
            if error.code == 404 { throw DeletionSnapshot.stale }
            throw DeletionSnapshot.unsupported
        }
    }

    private func readSnapshot(_ target: DeletionTarget, using client: any TDLibRequesting, grant: Grant?) async throws -> DeletionSnapshot {
        let revision = await monitor.historyRevision(target.chat)
        let user = try await DeletionSnapshot.currentUser(using: client)
        if let grant, grant.scopes.contains(where: \.isDeletion), grant.deletionUserId != user {
            throw APIError(status: 403, code: "deletion_grant_mismatch",
                           message: "Approve a new deletion grant for this Telegram user.")
        }
        var items: [DeletionItem] = []
        for id in target.ids {
            let fields: JSONObject = ["chat_id": target.chat, "message_id": id]
            let message = try await client.request("getMessage", fields).object
            guard message.type == "message", message.int64("chat_id") == target.chat, message.int64("id") == id,
                  let outgoing = message.bool("is_outgoing") else { throw DeletionSnapshot.stale }
            let properties = try await client.request("getMessageProperties", fields).object
            guard properties.type == "messageProperties" else { throw DeletionSnapshot.unsupported }
            items.append(DeletionItem(id: id, outgoing: outgoing, editDate: message.int("edit_date") ?? 0,
                                      rights: try DeletionRights(properties)))
        }
        // Read the latest message last, after potentially slow per-message checks.
        let chat = try await client.request("getChat", ["chat_id": target.chat]).object
        guard chat.type == "chat", chat.int64("id") == target.chat, let peer = chat.object("type") else { throw DeletionSnapshot.unsupported }
        let type: ChatType
        switch peer.type {
        case "chatTypePrivate" where peer.int64("user_id") == target.chat && target.chat > 0: type = .private
        case "chatTypeBasicGroup": type = .basicGroup
        case "chatTypeSupergroup": type = peer.bool("is_channel") == false ? .supergroup : .channel
        default: throw DeletionSnapshot.unsupported
        }
        let rights = try DeletionRights(chat)
        guard let last = chat.object("last_message"), let id = last.int64("id"), id > 0,
              last.int64("chat_id") == target.chat, MessageId.toInternal(MessageId.toPublic(id)) == id,
              await monitor.historyRevision(target.chat) == revision else { throw DeletionSnapshot.stale }
        return DeletionSnapshot(user: user, type: type, last: id, lastEdit: last.int("edit_date") ?? 0,
                                revision: revision, rights: rights, items: items)
    }
}
