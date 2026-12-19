import GatewayCore
import Hummingbird

extension AppRoutes {
    /// Never infer the primary account for destructive operations.
    func registerDeletion(on group: RouterGroup<GatewayRequestContext>) {
        let routes = group.group("/chats/:chat_id/deletion")
        routes.post("/options") { request, context in
            let service = try context.requireAccount().deletion
            return try await json(service.getDeletionOptions(jsonBody(request, context), chat: actionChat(context), as: context.requirePrincipal()))
        }
        routes.post("/clearHistory") { request, context in
            let service = try context.requireAccount().deletion
            return try await json(service.clearHistory(jsonBody(request, context), chat: actionChat(context), as: context.requirePrincipal()))
        }
        routes.post("/deleteChat") { request, context in
            let service = try context.requireAccount().deletion
            return try await json(service.deleteChat(jsonBody(request, context), chat: actionChat(context), as: context.requirePrincipal()))
        }
        routes.post("/deleteMessages") { request, context in
            let service = try context.requireAccount().deletion
            return try await json(service.deleteMessages(jsonBody(request, context), chat: actionChat(context), as: context.requirePrincipal()))
        }
    }
}
