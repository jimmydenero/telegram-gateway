import Foundation
import GatewayCore
import Hummingbird
import HTTPTypes
import HummingbirdWebSocket
import Logging
import NIOCore

/// Builds the Hummingbird application for docs/api.md: every route in the endpoint index,
/// bound to `127.0.0.1` only. The daemon runs it; tests drive it in-process.
public enum GatewayServer {
    public static func buildRouter(deps: Dependencies) -> Router<GatewayRequestContext> {
        let router = Router(context: GatewayRequestContext.self)
        router.add(middleware: ErrorMiddleware(logger: deps.logger))

        let open = router.group("/v1")
        PublicRoutes(deps: deps).register(on: open)
        // The stream authenticates after the upgrade (close code 4401): a refused upgrade
        // cannot carry a JSON 401 through the WebSocket channel.
        EventStream(deps: deps).register(on: open)

        // Account lifecycle routes (`/v1/accounts`, `/v1/accounts/:account_id`).
        let accountsGroup = router.group("/v1/accounts")
            .add(middleware: GlobalAuthMiddleware(accounts: deps.accounts, rateLimiter: deps.rateLimiter))
        AccountRoutes(deps: deps).register(on: accountsGroup)

        // Account-scoped routes (`/v1/accounts/:account_id/*`).
        let scoped = router.group("/v1/accounts/:account_id")
            .add(middleware: AuthMiddleware(accounts: deps.accounts, rateLimiter: deps.rateLimiter, scoped: true))
        AppRoutes(deps: deps).register(on: scoped)
        AppRoutes(deps: deps).registerDeletion(on: scoped)
        scoped.post("/chats/:chat_id/composer/:action") { request, context in
            let principal = try context.requirePrincipal()
            guard principal.isAdmin else { throw APIError.adminOnly }
            guard let action = ComposerAction(rawValue: try context.parameters.require("action")) else { throw APIError.notFound }
            let chat = try parseChatId(context.parameters.require("chat_id"), field: "chat_id")
            var body = try await jsonBody(request, context, limit: action == .album ? ActionInput.maxUploadBodyBytes : nil)
            if let name = HTTPField.Name("Idempotency-Key"), let header = request.headers[name] {
                guard body["idempotency_key"] == nil || body["idempotency_key"] == .string(header) else {
                    throw APIError.invalidRequest("idempotency_key", "conflicting keys")
                }
                body["idempotency_key"] = .string(header)
            }
            return json(try await context.requireAccount().composer(action, body, chat: chat, as: principal))
        }
        // A changed primary account must never redirect a group action or a creation retry.
        scoped.get("/groups/capabilities") { _, context in
            let runtime = try context.requireAccount()
            return json(try await runtime.groupCapabilities(as: context.requirePrincipal()))
        }
        scoped.post("/groups/:action") { request, context in
            guard let action = GroupAction(rawValue: try context.parameters.require("action")) else { throw APIError.notFound }
            let runtime = try context.requireAccount()
            let body = try await jsonBody(request, context, limit: action == .updateGroup ? ActionInput.maxUploadBodyBytes : nil)
            let result = try await runtime.group(action, body, as: context.requirePrincipal())
            return json(result, status: action == .createGroup && result["replayed"] == false ? .created : .ok)
        }
        let scopedAdmin = scoped.group("/admin").add(middleware: AdminOnlyMiddleware())
        AdminRoutes(deps: deps).registerAccountScoped(on: scopedAdmin)
        let scopedAuth = scoped.group("/auth").add(middleware: AdminOnlyMiddleware())
        AdminRoutes(deps: deps).registerAuthRoutes(on: scopedAuth)

        // Legacy unscoped routes (`/v1/*` and `/v1/admin/*`): 100% backwards-compatible.
        let authed = router.group("/v1")
            .add(middleware: AuthMiddleware(accounts: deps.accounts, rateLimiter: deps.rateLimiter, scoped: false))
        AppRoutes(deps: deps).register(on: authed)
        let admin = authed.group("/admin").add(middleware: AdminOnlyMiddleware())
        AdminRoutes(deps: deps).registerLegacyAndGlobal(on: admin)
        return router
    }

    public static func buildApplication(deps: Dependencies, port: Int, logger: Logger) -> Application<RouterResponder<GatewayRequestContext>> {
        let router = buildRouter(deps: deps)
        return Application(
            router: router,
            server: .http1WebSocketUpgrade(webSocketRouter: router),
            configuration: .init(address: .hostname("127.0.0.1", port: port), serverName: "TelegramGateway"),
            logger: logger
        )
    }
}
