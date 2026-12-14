import GatewayCore
import Hummingbird

extension AppRoutes {
    func actionChat(_ context: GatewayRequestContext) throws -> Int64 {
        try parseChatId(context.parameters.require("chat_id"), field: "chat_id")
    }
    func actionMessage(_ context: GatewayRequestContext) throws -> Int64 {
        guard let id = Int64(try context.parameters.require("message_id")), id > 0, id <= Int64.max >> 20 else { throw APIError.invalidRequest("message_id", "must be a message id") }
        return id
    }
    func forward(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let messages = try await account.sender.forward(jsonBody(request, context), to: actionChat(context), as: context.requirePrincipal())
        return json(["messages": .array(messages.map(\.json))], status: .created)
    }
    func edit(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let message = try await account.sender.edit(jsonBody(request, context), chat: actionChat(context), message: actionMessage(context), as: context.requirePrincipal())
        return json(["message": message.json])
    }
    func deleteMessages(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        try await account.sender.delete(jsonBody(request, context), chat: actionChat(context), as: context.requirePrincipal())
        return noContent()
    }
    func react(_ request: Request, _ context: GatewayRequestContext, remove: Bool) async throws -> Response {
        let account = try context.requireAccount()
        try await account.sender.react(jsonBody(request, context), chat: actionChat(context), message: actionMessage(context), remove: remove, as: context.requirePrincipal())
        return noContent()
    }
    func vote(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        try await account.sender.vote(jsonBody(request, context), chat: actionChat(context), message: actionMessage(context), as: context.requirePrincipal())
        return noContent()
    }
    func settings(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        let chat = try await account.sender.settings(jsonBody(request, context), chat: actionChat(context), as: principal)
        return json(["chat": chat.json(isMonitored: true, includeUser: principal.grant?.has(.contactsRead) ?? true)])
    }
    func markRead(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        try await account.grants.require(.messagesMarkRead, principal)
        let body = try await jsonBody(request, context)
        var upTo: Int64?
        if let raw = try body.optionalString("up_to_message_id") {
            guard let id = Int64(raw), id > 0 else { throw APIError.invalidRequest("up_to_message_id", "must be a message id string") }
            upTo = id
        }
        let mentions = try ActionInput.bool(body, "mentions")
        let chat = try await account.reader.markRead(chat: actionChat(context), upTo: upTo, mentions: mentions, as: principal)
        return json(["chat": chat.json(isMonitored: true, includeUser: principal.grant?.has(.contactsRead) ?? true)])
    }
    func startChat(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let account = try context.requireAccount()
        let principal = try context.requirePrincipal()
        let chat = try await account.sender.startChat(jsonBody(request, context), as: principal, store: account.store, monitor: account.monitor)
        return json(["chat": chat.json(isMonitored: true, includeUser: principal.grant?.has(.contactsRead) ?? true)], status: .created)
    }
}
