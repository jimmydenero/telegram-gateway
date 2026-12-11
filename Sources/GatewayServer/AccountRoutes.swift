import Foundation
import GatewayCore
import Hummingbird

/// Account lifecycle endpoints (`/v1/accounts` and `/v1/accounts/:account_id`).
struct AccountRoutes {
    let deps: Dependencies

    func register(on group: RouterGroup<GatewayRequestContext>) {
        group.get("") { _, context in try await list(context) }
        group.get("/:account_id") { _, context in try await get(context) }

        let admin = group.add(middleware: AdminOnlyMiddleware())
        admin.post("") { request, context in try await create(request, context) }
        admin.patch("/:account_id") { request, context in try await update(request, context) }
        admin.delete("/:account_id") { request, context in try await delete(request, context) }
    }

    func list(_ context: GatewayRequestContext) async throws -> Response {
        let principal = try context.requirePrincipal()
        if principal.isAdmin {
            let (primaryId, records) = await deps.accounts.listRecords()
            var items: [JSONValue] = []
            for record in records {
                items.append(try await deps.accounts.accountSummaryJSON(for: record.id))
            }
            return json([
                "primary_account_id": .optional(primaryId),
                "accounts": .array(items),
            ])
        } else {
            // App tokens only ever see their own account (never reveal other accounts exist).
            let account = try context.requireAccount()
            let summary = try await deps.accounts.accountSummaryJSON(for: account.id)
            return json([
                "primary_account_id": .string(account.id),
                "accounts": .array([summary]),
            ])
        }
    }

    func get(_ context: GatewayRequestContext) async throws -> Response {
        let principal = try context.requirePrincipal()
        let accountId = try requireValidAccountId(context)
        if !principal.isAdmin {
            guard let owning = context.accountRuntime, owning.id == accountId else {
                throw APIError.invalidToken
            }
        }
        let summary = try await deps.accounts.accountSummaryJSON(for: accountId)
        let status = try await deps.accounts.accountStatusJSON(
            for: accountId, startedAt: deps.startedAt, version: deps.version, includeLinks: false, links: nil
        )
        return json(["account": summary, "status": status])
    }

    func create(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let body = try await jsonBody(request, context)
        let label = try body.optionalString("label")
        let setPrimary = body["primary"]?.boolValue ?? body["is_primary"]?.boolValue ?? body["set_primary"]?.boolValue ?? false
        let (record, _) = try await deps.accounts.createAccount(label: label, setPrimary: setPrimary)
        let summary = try await deps.accounts.accountSummaryJSON(for: record.id)
        let status = try await deps.accounts.accountStatusJSON(
            for: record.id, startedAt: deps.startedAt, version: deps.version, includeLinks: false, links: nil
        )
        return json(["account": summary, "status": status], status: .created)
    }

    func update(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let accountId = try requireValidAccountId(context)
        let body = try await jsonBody(request, context)
        let labelPatch: FieldPatch<String?>
        if body.keys.contains("label") {
            labelPatch = .set(try body.optionalString("label"))
        } else {
            labelPatch = .unchanged
        }
        let setPrimary = body["primary"]?.boolValue ?? body["is_primary"]?.boolValue ?? false
        _ = try await deps.accounts.updateAccount(accountId, label: labelPatch, setPrimary: setPrimary)
        let summary = try await deps.accounts.accountSummaryJSON(for: accountId)
        let primaryId = await deps.accounts.primaryAccountId()
        return json([
            "account": summary,
            "primary_account_id": .optional(primaryId),
        ])
    }

    func delete(_ request: Request, _ context: GatewayRequestContext) async throws -> Response {
        let accountId = try requireValidAccountId(context)
        let force = Query(request).bool("force")
        try await deps.accounts.deleteAccount(accountId, force: force)
        return noContent()
    }

    private func requireValidAccountId(_ context: GatewayRequestContext) throws -> String {
        let accountId = try context.parameters.require("account_id")
        guard Identifiers.isValidAccountId(accountId) else {
            throw APIError.invalidRequest("account_id", "must match ^[a-z][a-z0-9_-]{0,63}$")
        }
        return accountId
    }
}
