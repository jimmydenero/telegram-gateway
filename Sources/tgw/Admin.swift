import ArgumentParser
import Foundation
import GatewayCore

/// Shared plumbing for the daemon-backed commands: find the daemon (port from config.json /
/// TGW_PORT), the admin token (login Keychain), and print replies.
enum Admin {
    static func client() throws -> GatewayClient {
        let paths = Paths.resolve()
        let config = try Config.load(paths: paths)
        let secrets = Secrets.resolve(config: config, paths: paths)
        guard let token = try Secrets.existingAdminToken(secrets) else {
            throw CLIError("""
                no admin token in \(secrets.description). The daemon creates it on first run: \
                install it with `tgw daemon install` or run GatewayDaemon once.
                """)
        }
        return GatewayClient(port: config.port, token: token)
    }

    /// Throws a readable error for a non-2xx reply.
    static func check(_ reply: GatewayClient.Reply) throws -> JSONValue {
        guard reply.isSuccess else {
            let code = reply.errorCode ?? "http_\(reply.status)"
            let message = reply.errorMessage ?? reply.json.serializedString()
            let id = reply.requestId.map { " (request \($0))" } ?? ""
            throw CLIError("\(code): \(message)\(id)")
        }
        return reply.json
    }

    /// Prints rows as aligned columns.
    static func table(_ header: [String], _ rows: [[String]]) {
        let all = [header] + rows
        var widths = header.map(\.count)
        for row in all {
            for (i, cell) in row.enumerated() where i < widths.count { widths[i] = max(widths[i], cell.count) }
        }
        for row in all {
            let line = row.enumerated().map { i, cell in
                i == row.count - 1 ? cell : cell.padding(toLength: widths[i], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
            print(line)
        }
    }

    static func messageSummary(_ message: JSONValue) -> String {
        let msgId = message["id"]?.stringValue ?? ""
        let sender = message["sender"]?["display_name"]?.stringValue ?? ""
        let text = (message["text"]?.stringValue ?? "").replacingOccurrences(of: "\n", with: " ")
        let media = (message["media"]?.arrayValue ?? []).compactMap { $0["kind"]?.stringValue }.joined(separator: ",")
        let protected = message["protected_content"] != .bool(false)
        return "msg=\(msgId) protected_content=\(protected) from=\(sender)\(media.isEmpty ? "" : " [\(media)]") \(text.prefix(120))"
    }

    static func short(_ date: JSONValue?) -> String {
        date?.stringValue ?? "-"
    }

    static func idList(_ value: JSONValue?) -> String {
        (value?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: ",")
    }

    /// Resolves an optional `--account` / `TGW_ACCOUNT` selector (id, label, `@username`, or
    /// Telegram user id) to a canonical `account_id`, or returns `nil` when omitted (targets primary).
    static func resolveAccountId(_ selector: String?, client: GatewayClient) async throws -> String? {
        let raw = (selector ?? ProcessInfo.processInfo.environment["TGW_ACCOUNT"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return nil }
        let reply = try await client.get("/v1/accounts")
        guard reply.isSuccess, let accounts = reply.json["accounts"]?.arrayValue else {
            if Identifiers.isValidAccountId(raw) { return raw }
            throw CLIError("cannot resolve account '\(raw)': \(reply.errorMessage ?? "GET /v1/accounts failed")")
        }
        let needle = raw.hasPrefix("@") ? String(raw.dropFirst()).lowercased() : raw.lowercased()
        for item in accounts {
            guard let id = item["id"]?.stringValue else { continue }
            if id.lowercased() == needle { return id }
            if let label = item["label"]?.stringValue, label.lowercased() == needle { return id }
            if let username = item["account"]?["username"]?.stringValue, username.lowercased() == needle { return id }
            if let userId = item["account"]?["user_id"]?.stringValue, userId == raw { return id }
        }
        if Identifiers.isValidAccountId(raw) { return raw }
        throw CLIError("no account matching '\(raw)' (run `tgw accounts list`)")
    }

    /// `/v1/accounts/<id>` when an account is selected, else `/v1`.
    static func prefix(accountId: String?) -> String {
        accountId.map { "/v1/accounts/\($0)" } ?? "/v1"
    }
}

/// `--json` on a command prints the raw reply instead of a table.
struct OutputOptions: ParsableArguments {
    @Flag(help: "Print the daemon's JSON reply instead of a table.")
    var json = false
}

/// `--account` (or `TGW_ACCOUNT`) targets a specific Telegram account instead of the primary.
struct AccountOptions: ParsableArguments {
    @Option(help: "Target account id, label, @username, or user id (defaults to TGW_ACCOUNT or primary).")
    var account: String?
}
