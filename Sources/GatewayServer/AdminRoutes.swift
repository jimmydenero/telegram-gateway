import Foundation
import GatewayCore
import GatewayLink
import HTTPTypes
import Hummingbird
import TDLibClient

/// `/v1/admin/*` and `/v1/accounts/:account_id/admin/*` (docs/api.md "Admin" sections).
/// Every route here runs behind `AdminOnlyMiddleware`.
struct AdminRoutes {
    let deps: Dependencies

    /// Legacy `/v1/admin/*`: includes global `/reload`, `/links`, multi-account summary in `/status`,
    /// plus all account-scoped admin routes targeting `primary_account_id`.
    func registerLegacyAndGlobal(on group: RouterGroup<GatewayRequestContext>) {
        group.get("/status") { _, context in try await legacyStatus(context) }
        group.post("/reload") { _, _ in try await reload() }
        group.get("/links") { _, _ in json(["links": await linksJSON()]) }
        registerAccountAdminBody(on: group)
    }

    /// Account-scoped `/v1/accounts/:account_id/admin/*`.
    func registerAccountScoped(on group: RouterGroup<GatewayRequestContext>) {
        group.get("/status") { _, context in try await accountStatus(context) }
        registerAccountAdminBody(on: group)
    }

    /// Direct auth routes mounted at `/v1/accounts/:account_id/auth/*` (and under `/admin/auth/*`).
    func registerAuthRoutes(on group: RouterGroup<GatewayRequestContext>) {
        group.get("") { _, context in try await auth(context) }
        group.post("/qr") { _, context in
            let account = try context.requireAccount()
            let others = await deps.accounts.otherUserIds(excluding: account.id)
            return try await authStep(context) { try await account.telegram.requestQr(otherUserIds: others) }
        }
        group.post("/phone") { request, context in
            let account = try context.requireAccount()
            let body = try await jsonBody(request, context)
            let phone = try body.requiredString("phone_number")
            return try await authStep(context) { try await account.telegram.setPhoneNumber(phone) }
        }
        group.post("/code") { request, context in
            let account = try context.requireAccount()
            let body = try await jsonBody(request, context)
            let code = try body.requiredString("code")
            return try await authStep(context) { try await account.telegram.checkCode(code) }
        }
        group.post("/password") { request, context in
            let account = try context.requireAccount()
            let body = try await jsonBody(request, context)
            let password = try body.requiredString("password")
            return try await authStep(context) { try await account.telegram.checkPassword(password) }
        }
        group.post("/email") { request, context in
            let account = try context.requireAccount()
            let body = try await jsonBody(request, context)
            let email = try body.requiredString("email_address")
            return try await authStep(context) { try await account.telegram.setEmailAddress(email) }
        }
        group.post("/email_code") { request, context in
            let account = try context.requireAccount()
            let body = try await jsonBody(request, context)
            let code = try body.requiredString("code")
            return try await authStep(context) { try await account.telegram.checkEmailCode(code) }
        }
        group.post("/logout") { _, context in
            let account = try context.requireAccount()
            await deps.accounts.clearAuthError(for: account.id)
            try await account.telegram.logOut()
            await deps.accounts.clearAccountMetadata(account.id)
            return try await auth(context)
        }
    }

    private func registerAccountAdminBody(on group: RouterGroup<GatewayRequestContext>) {
        let authGroup = group.group("/auth")
        registerAuthRoutes(on: authGroup)

        group.get("/access-requests") { request, context in try await accessRequests(request, context) }
        group.post("/access-requests/:id/approve") { request, context in try await approve(request, context) }
        group.post("/access-requests/:id/deny") { request, context in try await deny(request, context) }
        group.get("/grants") { request, context in try await grants(request, context) }
        group.get("/grants/:id") { _, context in try await grant(context) }
        group.delete("/grants/:id") { _, context in try await revoke(context) }
        group.post("/grants/:id/webhook/resume") { _, context in try await resumeWebhook(context) }
        group.get("/grants/:id/deliveries") { request, context in try await deliveries(request, context) }
        group.get("/chats") { request, context in try await chats(request, context) }
        group.get("/folders") { _, context in try await folders(context) }
        group.get("/monitored-chats") { _, context in try await monitoredChats(context) }
        group.put("/monitored-chats") { request, context in try await putMonitoredChats(request, context) }
        group.post("/events/prune") { request, context in try await prune(request, context) }
    }

    // MARK: Status and login

    /// Account-scoped `GET /v1/accounts/:account_id/admin/status`.
    func accountStatus(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let links = context.viaLink ? nil : await linksJSON()
        let status = try await deps.accounts.accountStatusJSON(
            for: account.id, startedAt: deps.startedAt, version: deps.version, includeLinks: !context.viaLink, links: links
        )
        return json(status)
    }

    /// Legacy `GET /v1/admin/status`: primary account's full status plus additive
    /// `primary_account_id` and `accounts` summary list.
    func legacyStatus(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let links = context.viaLink ? nil : await linksJSON()
        var body = try await deps.accounts.accountStatusJSON(
            for: account.id, startedAt: deps.startedAt, version: deps.version, includeLinks: !context.viaLink, links: links
        ).objectValue ?? [:]
        let (primaryId, records) = await deps.accounts.listRecords()
        var summaries: [JSONValue] = []
        for record in records {
            summaries.append(try await deps.accounts.accountSummaryJSON(for: record.id))
        }
        body["primary_account_id"] = .optional(primaryId)
        body["accounts"] = .array(summaries)
        return json(.object(body))
    }

    /// Every link to Volgenic and its state (docs/link.md "Link state").
    func linksJSON() async -> JSONValue {
        .array(await deps.links?.statuses().map(\.json) ?? [])
    }

    /// Re-reads config.json and brings every account's Telegram session in line with it, without
    /// touching event logs, grants or open connections.
    func reload() async throws -> Response {
        guard let reloader = deps.reloader else { throw APIError.notFound }
        let result = try await reloader.reload()
        deps.logger.info("reload: telegram \(result.telegram.rawValue), restart required for \(result.restartRequired)")
        return json(result.json)
    }

    func auth(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        try? await deps.accounts.reconcileReadyAccount(account.id)
        let state = await account.telegram.authState()
        var hint: JSONValue = .null
        if case .waitPassword(let h) = state, !h.isEmpty { hint = .string(h) }
        let code = await account.telegram.codeInfo()
        let authError = await deps.accounts.authError(for: account.id)
        return json([
            "account_id": .string(account.id),
            "auth_state": .string(state?.apiName ?? "unknown"),
            "qr_link": .optional(await account.telegram.qrLink()),
            "phone_hint": .optional(code?.phoneNumber.isEmpty == false ? code?.phoneNumber : nil),
            "code_type": .optional(code?.type),
            "password_hint": hint,
            "error": authError?.json["error"] ?? .null,
        ])
    }

    private func authStep(_ context: GatewayRequestContext, _ step: () async throws -> Void) async throws -> Response {
        let account = try context.requireAccount()
        await deps.accounts.clearAuthError(for: account.id)
        try await step()
        try await deps.accounts.reconcileReadyAccount(account.id)
        return try await auth(context)
    }

    // MARK: Access requests

    func accessRequests(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let all = Query(request).bool("all")
        let requests = try await account.accessRequests.list(all: all)
        var items: [JSONValue] = []
        for r in requests { items.append(try await account.accessRequests.adminJSON(r)) }
        return json(["access_requests": .array(items)])
    }

    func approve(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let id = try context.parameters.require("id")
        let body = try await jsonBody(request, context)
        let chatIds = try body.ids("chat_ids")
        let folderId = try body.optionalString("folder_id").map { try parseChatId($0, field: "folder_id") }
        let chats: GrantChats
        switch (chatIds, folderId) {
        case (let ids?, nil): chats = .list(ids)
        case (nil, let folder?): chats = .folder(id: folder)
        default: throw APIError.invalidRequest("chat_ids", "exactly one of chat_ids or folder_id is required")
        }
        let scopes = try body.scopes("scopes", required: false)
        // Old clients preselect even unknown permissions and echo the whole list.
        if scopes?.contains(where: \.isDeletion) == true, body["confirm_deletion_scopes"] != true {
            throw APIError.invalidRequest("confirm_deletion_scopes", "explicit approval of deletion permissions required")
        }
        let grant = try await account.accessRequests.approve(id, .init(chats: chats, scopes: scopes))
        await account.dispatcher?.syncLoops()
        return json(try await account.grants.json(grant))
    }

    func deny(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let id = try context.parameters.require("id")
        let body = try await jsonBody(request, context)
        try await account.accessRequests.deny(id, reason: try body.optionalString("reason"))
        return json(["status": "denied"])
    }

    // MARK: Grants

    func grants(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let includeRevoked = Query(request).bool("include_revoked")
        var items: [JSONValue] = []
        for grant in try await account.grants.list(includeRevoked: includeRevoked) { items.append(try await account.grants.json(grant)) }
        return json(["grants": .array(items)])
    }

    func grant(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let id = try context.parameters.require("id")
        guard let grant = try await account.grants.grant(id) else { throw APIError.notFound }
        let delivered = try await account.store.eventsDelivered(grantId: id, since: deps.clock.now.addingTimeInterval(-86_400))
        let connections = await deps.rateLimiter.slotsInUse("ws:\(account.id):\(id)")
        return json([
            "grant": try await account.grants.json(grant),
            "stats": ["events_delivered_24h": .number(Double(delivered)), "websocket_connections": .number(Double(connections))],
        ])
    }

    func revoke(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let id = try context.parameters.require("id")
        try await account.grants.revoke(id)
        return noContent()
    }

    func resumeWebhook(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let id = try context.parameters.require("id")
        let webhook = try await account.grants.resumeWebhook(grantId: id)
        await account.dispatcher?.wake(grantId: id)
        return json(Grants.webhookSettingsJSON(webhook, secret: nil))
    }

    func deliveries(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let id = try context.parameters.require("id")
        guard try await account.grants.grant(id) != nil else { throw APIError.notFound }
        let limit = try Query(request).int("limit", default: 50, range: 1...200)
        var rows = try await account.store.deliveries(grantId: id, limit: limit + 1)
        let hasMore = rows.count > limit
        if hasMore { rows.removeLast() }
        return json(["deliveries": .array(rows.map(\.json)), "has_more": .bool(hasMore)])
    }

    // MARK: Chats, folders, monitored set

    func chats(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let query = Query(request)
        let monitored = try await account.store.effectiveMonitoredChatIds()
        guard query.bool("all") else {
            var items: [JSONValue] = []
            for chat in try await account.store.chats(monitored.sorted()) {
                items.append(await account.live(chat).json(isMonitored: true))
            }
            return json(["chats": .array(items)])
        }
        let limit = try query.int("limit", default: 200, range: 1...500)
        let offset = query.string("cursor").flatMap(AdminRoutes.decodeCursor) ?? 0
        _ = try await account.telegram.requireLive()
        let list = query.string("list") ?? "main"
        guard list == "main" || list == "archive" else { throw APIError.invalidRequest("list", "must be main or archive") }
        let ids = try await account.translator.chatList(archived: list == "archive")
        let slice = ids.dropFirst(offset).prefix(limit)
        var items: [JSONValue] = []
        for id in slice {
            guard let info = try? await account.translator.chatInfo(id) else { continue } // secret chats are omitted
            try await account.store.upsertChat(info, now: deps.clock.now)
            items.append(info.json(isMonitored: monitored.contains(id)))
        }
        let next = offset + slice.count
        return json(["chats": .array(items), "has_more": .bool(next < ids.count), "next_cursor": .string(AdminRoutes.encodeCursor(next))])
    }

    static func encodeCursor(_ offset: Int) -> String { "c_" + Identifiers.base64url(Data(String(offset).utf8)) }

    static func decodeCursor(_ cursor: String) -> Int? {
        guard cursor.hasPrefix("c_") else { return nil }
        var base64 = String(cursor.dropFirst(2)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64), let text = String(data: data, encoding: .utf8) else { return nil }
        return Int(text)
    }

    func folders(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let monitored = try await account.store.monitoredSet()
        let folders = try await account.store.folders()
        return json(["folders": .array(folders.map { folder in
            [
                "id": .id(folder.id), "title": .string(folder.title),
                "chat_ids": .array(folder.chatIds.map { .id($0) }), "is_monitored": .bool(monitored.folderIds.contains(folder.id)),
            ]
        })])
    }

    func monitoredChats(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let set = try await account.store.monitoredSet()
        let effective = try await account.store.effectiveMonitoredChatIds().sorted()
        return json([
            "chat_ids": .array(set.chatIds.map { .id($0) }),
            "folder_ids": .array(set.folderIds.map { .id($0) }),
            "effective_chat_ids": .array(effective.map { .id($0) }),
        ])
    }

    func putMonitoredChats(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let body = try await jsonBody(request, context)
        guard let chatIds = try body.ids("chat_ids") else { throw APIError.invalidRequest("chat_ids", "is required (an array, possibly empty)") }
        guard let folderIds = try body.ids("folder_ids") else { throw APIError.invalidRequest("folder_ids", "is required (an array, possibly empty)") }
        try await account.monitor.setMonitoredSet(MonitoredSet(chatIds: chatIds, folderIds: folderIds))
        return try await monitoredChats(context)
    }

    // MARK: Pruning

    func prune(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let body = try await jsonBody(request, context)
        let force = body["force"]?.boolValue ?? false
        let boundary: Int64
        if let beforeSeq = body["before_seq"] {
            guard let value = beforeSeq.int64Value, value > 0 else { throw APIError.invalidRequest("before_seq", "must be a positive integer") }
            boundary = value
        } else if let olderThan = body["older_than"]?.stringValue {
            guard let date = Timestamp.parse(olderThan) else { throw APIError.invalidRequest("older_than", "must be an RFC 3339 timestamp") }
            boundary = try await account.eventLog.seq(recordedAtOrAfter: date)
        } else {
            throw APIError.invalidRequest("before_seq", "one of before_seq or older_than is required")
        }
        let (deleted, oldest) = try await Maintenance.pruneEvents(boundary: boundary, force: force, eventLog: account.eventLog, grants: account.grants)
        return json(["deleted": .number(Double(deleted)), "oldest_seq": .number(Double(oldest))])
    }
}
