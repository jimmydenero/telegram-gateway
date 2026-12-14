import Foundation
import GatewayCore
import HTTPTypes
import Hummingbird
import NIOCore
import TDLibClient

/// Unauthenticated routes: health and the app side of the access-request flow.
struct PublicRoutes {
    let deps: Dependencies

    func register(on group: RouterGroup<GatewayRequestContext>) {
        group.get("/health") { _, _ in try await health() }
        group.post("/access-requests") { request, context in try await createAccessRequest(request, context, scopedAccountId: nil) }
        group.get("/access-requests/:id") { _, context in try await pollAccessRequest(context, scopedAccountId: nil) }
        group.post("/accounts/:account_id/access-requests") { request, context in
            let accountId = try context.parameters.require("account_id")
            return try await createAccessRequest(request, context, scopedAccountId: accountId)
        }
        group.get("/accounts/:account_id/access-requests/:id") { _, context in
            let accountId = try context.parameters.require("account_id")
            return try await pollAccessRequest(context, scopedAccountId: accountId)
        }
    }

    func health() async throws -> Response {
        let all = await deps.accounts.allRuntimes()
        var readyCount = 0
        for rt in all {
            if await rt.telegram.authStateName() == "ready" { readyCount += 1 }
        }
        let primary = await deps.accounts.primaryRuntime()
        let authState: String
        let connection: ConnectionState
        let headSeq: Int64
        if let primary {
            authState = await primary.telegram.authStateName()
            connection = await primary.telegram.connectionState()
            headSeq = try await primary.eventLog.headSeq()
        } else {
            authState = "unknown"
            connection = .waitingForNetwork
            headSeq = 0
        }
        let ok = authState == "ready" && connection == .ready
        return json([
            "status": ok ? "ok" : "degraded",
            "version": .string(deps.version),
            "started_at": .date(deps.startedAt),
            "time": .date(deps.clock.now),
            "tdlib": ["auth_state": .string(authState), "connection_state": .string(connection.rawValue)],
            "head_seq": .number(Double(headSeq)),
            "accounts_count": .number(Double(all.count)),
            "ready_accounts_count": .number(Double(readyCount)),
        ])
    }

    func createAccessRequest(_ request: Request, _ context: GatewayRequestContext, scopedAccountId: String?) async throws -> Response {
        let decision = await deps.rateLimiter.hit("access-requests:post", limit: 10)
        guard decision.allowed else { throw APIError.rateLimited(retryAfter: decision.retryAfter) }
        let body = try await jsonBody(request, context)

        let account: AccountRuntime
        let targetAccountId: String?
        if let scopedAccountId {
            targetAccountId = scopedAccountId
        } else {
            targetAccountId = try body.optionalString("account_id")
        }
        if let targetAccountId {
            guard let found = await deps.accounts.runtime(for: targetAccountId) else {
                throw APIError.accountNotFound(targetAccountId)
            }
            account = found
        } else {
            account = try await deps.accounts.primaryOrCreateDefault()
        }

        var requestedChats: [Int64]?
        if let raw = body["requested_chats"], raw != .null, raw != "any" {
            guard raw.arrayValue != nil else { throw APIError.invalidRequest("requested_chats", "must be an array of chat ids or \"any\"") }
            requestedChats = try body.ids("requested_chats")
        }
        var webhookUrl: String?
        if let webhook = body["webhook"], webhook != .null {
            guard let object = webhook.objectValue else { throw APIError.invalidRequest("webhook", "must be an object with url") }
            webhookUrl = try object.requiredString("url")
        }
        let submission = AccessRequests.Submission(
            name: try body.requiredString("name"),
            description: try body.requiredString("description"),
            scopes: try body.scopes("scopes", required: true) ?? [],
            requestedChats: requestedChats,
            webhookUrl: webhookUrl
        )
        let created = try await account.accessRequests.create(submission)
        let pollPath = scopedAccountId != nil
            ? "/v1/accounts/\(account.id)/access-requests/\(created.id)"
            : "/v1/access-requests/\(created.id)"
        return json([
            "request_id": .string(created.id),
            "account_id": .string(account.id),
            "poll_url": .string("http://127.0.0.1:\(deps.config.port)\(pollPath)"),
            "status": "pending",
            "expires_at": .date(created.expiresAt),
        ], status: .created)
    }

    func pollAccessRequest(_ context: GatewayRequestContext, scopedAccountId: String?) async throws -> Response {
        let id = try context.parameters.require("id")
        let decision = await deps.rateLimiter.throttle("access-request:\(id)", interval: 2)
        guard decision.allowed else { throw APIError.rateLimited(retryAfter: decision.retryAfter) }
        if let scopedAccountId {
            guard let account = await deps.accounts.runtime(for: scopedAccountId) else { throw APIError.accountNotFound(scopedAccountId) }
            guard let request = try await account.accessRequests.get(id) else { throw APIError.notFound }
            return json(try await account.accessRequests.pollJSON(request))
        }
        guard let (account, request) = try await deps.accounts.findAccessRequest(id) else { throw APIError.notFound }
        return json(try await account.accessRequests.pollJSON(request))
    }
}

/// Routes for app tokens (the admin token works too): own grant, webhook settings, chats,
/// events, history, sending, media. Registered under both `/v1/accounts/:account_id/*` and
/// legacy `/v1/*`.
struct AppRoutes {
    let deps: Dependencies

    func register(on group: RouterGroup<GatewayRequestContext>) {
        group.get("/me") { _, context in try await me(context) }
        group.get("/me/webhook") { _, context in try await getWebhook(context) }
        group.put("/me/webhook") { request, context in try await putWebhook(request, context) }
        group.delete("/me/webhook") { _, context in try await deleteWebhook(context) }
        group.post("/me/webhook/resume") { _, context in try await resumeWebhook(context) }
        group.get("/chats") { _, context in try await chats(context) }
        group.get("/chats/:chat_id") { _, context in try await chat(context) }
        group.get("/chats/:chat_id/messages") { request, context in try await history(request, context) }
        group.get("/messages/search") { request, context in try await searchMessages(request, context) }
        group.post("/chats/:chat_id/messages") { request, context in try await sendMessage(request, context) }
        group.post("/chats") { request, context in try await startChat(request, context) }
        group.patch("/chats/:chat_id") { request, context in try await settings(request, context) }
        group.post("/chats/:chat_id/forward") { request, context in try await forward(request, context) }
        group.patch("/chats/:chat_id/messages/:message_id") { request, context in try await edit(request, context) }
        group.delete("/chats/:chat_id/messages") { request, context in try await deleteMessages(request, context) }
        group.put("/chats/:chat_id/messages/:message_id/reactions") { request, context in try await react(request, context, remove: false) }
        group.delete("/chats/:chat_id/messages/:message_id/reactions") { request, context in try await react(request, context, remove: true) }
        group.post("/chats/:chat_id/messages/:message_id/poll") { request, context in try await vote(request, context) }
        group.post("/chats/:chat_id/read") { request, context in try await markRead(request, context) }
        group.get("/events") { request, context in try await events(request, context) }
        group.get("/media/:media_id") { request, context in try await media(request, context, head: false) }
        group.head("/media/:media_id") { request, context in try await media(request, context, head: true) }
    }

    // MARK: Grant

    func me(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        switch try context.requirePrincipal() {
        case .admin: return json(["grant": try await account.grants.adminGrantJSON()])
        case .app(let grant):
            let fresh = try await account.grants.grant(grant.id) ?? grant
            return json(["grant": try await account.grants.json(fresh)])
        }
    }

    /// The webhook endpoints need an app grant; the admin token has no webhook.
    private func appGrant(_ context: GatewayRequestContext) throws -> Grant {
        guard let grant = try context.requirePrincipal().grant else { throw APIError.webhookNotConfigured }
        return grant
    }

    func getWebhook(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let grant = try appGrant(context)
        let fresh = try await account.grants.grant(grant.id) ?? grant
        guard fresh.webhook != nil else {
            var error = APIError.webhookNotConfigured
            error.status = 404
            throw error
        }
        let full = try await account.grants.json(fresh)
        return json(full["webhook"] ?? .null)
    }

    func putWebhook(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let grant = try appGrant(context)
        let body = try await jsonBody(request, context)
        let url = try body.requiredString("url")
        try AccessRequests.validateWebhookUrl(url)
        let (webhook, secret) = try await account.grants.setWebhook(grantId: grant.id, url: url)
        await account.dispatcher?.wake(grantId: grant.id)
        return json(Grants.webhookSettingsJSON(webhook, secret: secret))
    }

    func deleteWebhook(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let grant = try appGrant(context)
        try await account.grants.deleteWebhook(grantId: grant.id)
        await account.dispatcher?.stop(grantId: grant.id)
        return noContent()
    }

    func resumeWebhook(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let grant = try appGrant(context)
        let webhook = try await account.grants.resumeWebhook(grantId: grant.id)
        await account.dispatcher?.wake(grantId: grant.id)
        return json(Grants.webhookSettingsJSON(webhook, secret: nil))
    }

    // MARK: Chats

    func chats(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        try await account.grants.require(.chatsRead, principal)
        let withContacts = principal.grant?.has(.contactsRead) ?? true
        var items: [JSONValue] = []
        for (chat, isMonitored) in try await account.grants.chats(for: principal) {
            items.append(await account.live(chat).json(isMonitored: isMonitored, includeUser: withContacts))
        }
        return json(["chats": .array(items)])
    }

    func chat(_ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        try await account.grants.require(.chatsRead, principal)
        let chatId = try parseChatId(try context.parameters.require("chat_id"), field: "chat_id")
        if let grant = principal.grant {
            guard try await account.grants.grantedChatIds(grant).contains(chatId) else { throw APIError.chatNotGranted }
        }
        guard let chat = try await account.store.chat(chatId) else { throw APIError.chatNotGranted }
        let monitored = try await account.store.effectiveMonitoredChatIds().contains(chatId)
        var live = await account.live(chat)
        // A single read of a private chat carries the other person's bio and groups in common
        // (docs/api.md "The chat object"): one getUserFullInfo, which the list never makes. Left
        // out while Telegram isn't connected.
        let withContacts = principal.grant?.has(.contactsRead) ?? true
        if withContacts, chat.type == .private, await account.telegram.isReady(), let user = await account.translator.userWithFullInfo(chatId) {
            live.user = user
        }
        return json(["chat": live.json(isMonitored: monitored, includeUser: withContacts)])
    }

    // MARK: History & Search

    static let searchPerMinute = 30

    func history(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        try await account.grants.require(.historyRead, principal)
        let chatId = try parseChatId(try context.parameters.require("chat_id"), field: "chat_id")
        try await account.grants.requireChat(chatId, principal)
        let query = Query(request)
        let rawBefore = query.string("before")
        let rawAround = query.string("around")
        if rawBefore != nil && rawAround != nil {
            throw APIError.invalidRequest("around", "cannot be combined with before")
        }

        if let rawAround {
            guard let around = Int64(rawAround), around > 0, around <= (Int64.max >> 20) else {
                throw APIError.invalidRequest("around", "must be a positive message id")
            }
            let limit = try query.clampedInt("limit", default: 50, range: 1...100)
            let decision = await deps.rateLimiter.hit("history:\(account.id):\(principal.rateLimitKey)", limit: 60)
            guard decision.allowed else { throw APIError.rateLimited(retryAfter: decision.retryAfter) }
            _ = try await account.telegram.requireLive()
            let page: HistoryAroundPage
            do {
                page = try await account.translator.historyAround(chatId: chatId, aroundPublicId: around, limit: limit)
            } catch let error as TDLibError {
                if let limited = APIError.floodWait(code: error.code, message: error.message) { throw limited }
                throw error
            }
            for tm in page.messages {
                for record in tm.media { try await account.store.recordMedia(record, chatId: chatId) }
            }
            return json([
                "messages": .array(page.messages.map { $0.message.json }),
                "has_more": .bool(page.hasOlder),
                "next_before": .id(page.messages.last?.message.id ?? around),
                "has_older": .bool(page.hasOlder),
                "has_newer": .bool(page.hasNewer),
            ])
        }

        let limit = try query.int("limit", default: 50, range: 1...100)
        let before = try query.int64("before") ?? 0
        let decision = await deps.rateLimiter.hit("history:\(account.id):\(principal.rateLimitKey)", limit: 60)
        guard decision.allowed else { throw APIError.rateLimited(retryAfter: decision.retryAfter) }
        _ = try await account.telegram.requireLive()
        let page: [TranslatedMessage]
        do {
            page = try await account.translator.history(chatId: chatId, fromInternalId: MessageId.toInternal(before), offset: 0, limit: limit)
        } catch let error as TDLibError {
            if let limited = APIError.floodWait(code: error.code, message: error.message) { throw limited }
            throw error
        }
        for tm in page {
            for record in tm.media { try await account.store.recordMedia(record, chatId: chatId) }
        }
        return json([
            "messages": .array(page.map { $0.message.json }),
            "has_more": .bool(page.count >= limit),
            "next_before": .id(page.last?.message.id ?? before),
        ])
    }

    func searchMessages(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        try await account.grants.require(.historyRead, principal)
        let query = Query(request)
        let q = (query.string("q") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { throw APIError.invalidRequest("q", "must be a non-empty search query") }
        let chatId: Int64?
        if let rawChatId = query.string("chat_id") {
            let parsed = try parseChatId(rawChatId, field: "chat_id")
            try await account.grants.requireChat(parsed, principal)
            chatId = parsed
        } else {
            chatId = nil
        }
        let limit = try query.clampedInt("limit", default: 25, range: 1...100)
        let cursor = query.string("cursor").flatMap { $0.isEmpty ? nil : $0 }
        let fromInternalId: Int64
        if chatId != nil, let cursor {
            guard let decoded = Translator.decodeSearchCursor(cursor) else {
                throw APIError.invalidRequest("cursor", "invalid search cursor")
            }
            fromInternalId = decoded
        } else {
            fromInternalId = 0
        }
        let decision = await deps.rateLimiter.hit("search:\(account.id):\(principal.rateLimitKey)", limit: Self.searchPerMinute)
        guard decision.allowed else { throw APIError.rateLimited(retryAfter: decision.retryAfter) }
        _ = try await account.telegram.requireLive()

        let page: SearchPage
        do {
            if let chatId {
                page = try await account.translator.searchChatMessages(chatId: chatId, query: q, fromInternalId: fromInternalId, limit: limit)
            } else {
                let allowedChats: Set<Int64>
                if let visible = try await account.grants.visibleChatIds(principal) {
                    allowedChats = visible
                } else {
                    allowedChats = try await account.store.effectiveMonitoredChatIds()
                }
                page = try await account.translator.searchMessages(query: q, offset: cursor ?? "", limit: limit, allowedChatIds: allowedChats)
            }
        } catch let error as TDLibError {
            if let limited = APIError.floodWait(code: error.code, message: error.message) { throw limited }
            throw error
        }

        var items: [JSONValue] = []
        items.reserveCapacity(page.messages.count)
        for tm in page.messages {
            for record in tm.media { try await account.store.recordMedia(record, chatId: tm.message.chatId) }
            var object = tm.message.json.objectValue ?? [:]
            let title: String?
            if !tm.chat.title.isEmpty {
                title = tm.chat.title
            } else if let cached = try await account.store.chat(tm.message.chatId)?.title, !cached.isEmpty {
                title = cached
            } else {
                title = nil
            }
            object["chat_title"] = .optional(title)
            items.append(.object(object))
        }
        return json([
            "messages": .array(items),
            "total_count": .optional(page.totalCount),
            "next_cursor": .optional(page.nextCursor),
            "has_more": .bool(page.hasMore),
        ])
    }

    // MARK: Sending

    func sendMessage(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        try await account.grants.require(.messagesSend, principal)
        let chatId = try parseChatId(try context.parameters.require("chat_id"), field: "chat_id")
        let body = try await jsonBody(request, context, limit: ActionInput.maxUploadBodyBytes)
        let message = try await account.sender.send(body, to: chatId, as: principal)
        return json(["message": message.json], status: .created)
    }

    // MARK: Events

    func events(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        let query = Query(request)
        let since = try query.int64("since") ?? 0
        let limit = try query.int("limit", default: 100, range: 1...1000)
        let filter = try await EventFilter(account: account, principal: principal, types: try query.eventTypes(), chatIds: try query.chatIds())
        let page: EventLog.Page
        do {
            page = try await account.eventLog.page(since: since, limit: limit, types: filter.types, chatIds: filter.chatIds, withContacts: filter.withContacts)
        } catch EventLog.PageError.historyPruned(let oldest) {
            throw APIError.historyPruned(oldestSeq: oldest)
        }
        return json([
            "events": .array(page.events.map { $0.json(accountId: account.id, includeContact: filter.withContacts) }),
            "has_more": .bool(page.hasMore),
            "next_since": .number(Double(page.nextSince)),
            "head_seq": .number(Double(page.headSeq)),
        ])
    }

    // MARK: Media

    func media(_ request: Request, _ context: GatewayRequestContext, head: Bool) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        try await account.grants.require(.mediaRead, principal)
        let mediaId = try context.parameters.require("media_id")
        // Never distinguish unknown from ungranted.
        guard let record = try await account.mediaCache.record(mediaId) else { throw APIError.chatNotGranted }
        let visible: Set<Int64>
        if let granted = try await account.grants.visibleChatIds(principal) { visible = granted } else { visible = try await account.store.effectiveMonitoredChatIds() }
        let referencedIn = try await account.store.mediaChatIds(mediaId)
        guard !referencedIn.isDisjoint(with: visible) else { throw APIError.chatNotGranted }

        var headers = HTTPFields()
        headers[.contentType] = record.media.mime ?? "application/octet-stream"
        headers[.eTag] = "\"\(mediaId)\""
        headers[.cacheControl] = "private, max-age=31536000, immutable"
        headers[.acceptRanges] = "bytes"
        if let name = record.media.fileName {
            headers[.contentDisposition] = "inline; filename=\"\(name.replacingOccurrences(of: "\"", with: ""))\""
        }
        if head {
            let cached = try await account.mediaCache.isCached(mediaId)
            headers[.cached] = cached ? "true" : "false"
            if let size = record.media.size { headers[.contentLength] = String(size) }
            return Response(status: .ok, headers: headers)
        }

        let slotKey = "media:\(account.id):\(principal.rateLimitKey)"
        let cachedAlready = try await account.mediaCache.isCached(mediaId)
        if !cachedAlready {
            _ = try await account.telegram.requireLive()
            guard await deps.rateLimiter.acquire(slotKey, max: 4) else { throw APIError.rateLimited(retryAfter: 5) }
        }
        let fetch: MediaCache.Fetch
        do {
            fetch = try await account.mediaCache.fetch(mediaId, wait: .seconds(30))
        } catch {
            if !cachedAlready { await deps.rateLimiter.release(slotKey) }
            throw error
        }
        if !cachedAlready { await deps.rateLimiter.release(slotKey) }

        switch fetch {
        case .downloading(let downloaded, let size):
            headers[.contentType] = "application/json; charset=utf-8"
            headers[.retryAfter] = "5"
            let body: JSONValue = ["status": "downloading", "media_id": .string(mediaId), "bytes_downloaded": .number(Double(downloaded)), "size": .optional(size)]
            return Response(status: .accepted, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: body.serialized())))
        case .ready(let path, let bytes):
            let fileIO = FileIO()
            if let range = request.headers[.range], let (lower, upper) = AppRoutes.parseRange(range, size: bytes) {
                headers[.contentRange] = "bytes \(lower)-\(upper)/\(bytes)"
                headers[.contentLength] = String(upper - lower + 1)
                let body = try await fileIO.loadFile(path: path, range: Int(lower)...Int(upper), context: context)
                return Response(status: .partialContent, headers: headers, body: body)
            }
            headers[.contentLength] = String(bytes)
            let body = try await fileIO.loadFile(path: path, context: context)
            return Response(status: .ok, headers: headers, body: body)
        }
    }

    /// `bytes=a-b`, `bytes=a-`, `bytes=-n` → inclusive bounds within `size`.
    static func parseRange(_ header: String, size: Int64) -> (Int64, Int64)? {
        guard size > 0, header.hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst("bytes=".count)
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let start = Int64(parts[0])
        let end = Int64(parts[1])
        switch (start, end) {
        case (let s?, let e?) where s <= e && s < size: return (s, min(e, size - 1))
        case (let s?, nil) where s < size: return (s, size - 1)
        case (nil, let n?) where n > 0: return (max(0, size - n), size - 1)
        default: return nil
        }
    }
}

/// What a principal may read from the log, narrowed by the request's own filters.
struct EventFilter {
    let types: Set<EventType>?
    let chatIds: Set<Int64>?
    /// Whether the principal holds `contacts:read` (admin does): the events reporting only the
    /// other person changing, and the `user` object on chat objects, are left out otherwise.
    let withContacts: Bool

    init(account: AccountRuntime, principal: Principal, types requested: Set<EventType>?, chatIds requestedChats: Set<Int64>?) async throws {
        withContacts = principal.grant?.has(.contactsRead) ?? true
        let allowedTypes = await account.grants.visibleEventTypes(principal)
        let allowedChats = try await account.grants.visibleChatIds(principal)
        switch (allowedTypes, requested) {
        case (nil, let r): types = r
        case (let a?, nil): types = a
        case (let a?, let r?): types = a.intersection(r)
        }
        switch (allowedChats, requestedChats) {
        case (nil, let r): chatIds = r
        case (let a?, nil): chatIds = a
        case (let a?, let r?): chatIds = a.intersection(r)
        }
    }
}
