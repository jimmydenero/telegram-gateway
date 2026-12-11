import ArgumentParser
import Foundation
import GatewayCore

/// `tgw search`: searches messages across monitored chats, or within a single monitored chat,
/// through the running gateway (`GET /v1/messages/search`).
struct Search: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Search messages across monitored chats, or within one chat (GET /v1/messages/search)."
    )

    @Argument(help: "The search query.")
    var query: String

    @Option(name: .customLong("chat"), parsing: .unconditional, help: "Limit search to this chat id (must be monitored).")
    var chat: String?

    @Option(help: "Maximum messages to return (1–100).")
    var limit = 25

    @Option(parsing: .unconditional, help: "Opaque cursor from a previous search reply.")
    var cursor: String?

    @OptionGroup var account: AccountOptions
    @OptionGroup var output: OutputOptions

    func validate() throws {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("search query must not be empty")
        }
        if let chat, Int64(chat) == nil {
            throw ValidationError("--chat must be a chat id, for example -1001234567890")
        }
        guard (1...100).contains(limit) else {
            throw ValidationError("--limit must be between 1 and 100")
        }
    }

    static func line(_ message: JSONValue) -> String {
        let date = Admin.short(message["date"])
        let chatId = message["chat_id"]?.stringValue ?? ""
        let chatTitle = message["chat_title"]?.stringValue ?? ""
        let msgId = message["id"]?.stringValue ?? ""
        let sender = message["sender"]?["display_name"]?.stringValue ?? ""
        let text = (message["text"]?.stringValue ?? "").replacingOccurrences(of: "\n", with: " ")
        let media = (message["media"]?.arrayValue ?? []).compactMap { $0["kind"]?.stringValue }.joined(separator: ",")
        let chatLabel = chatTitle.isEmpty ? chatId : "\(chatId) \"\(chatTitle)\""
        return "\(date)  \(chatLabel)  msg=\(msgId) from=\(sender)\(media.isEmpty ? "" : " [\(media)]") \(text.prefix(120))"
    }

    func run() async throws {
        let client = try Admin.client()
        let accountId = try await Admin.resolveAccountId(account.account, client: client)
        let reply = try await client.searchMessages(query: query, chatId: chat, limit: limit, cursor: cursor, accountId: accountId)
        let json = try Admin.check(reply)
        if output.json { print(json.pretty()); return }
        let messages = json["messages"]?.arrayValue ?? []
        for message in messages { print(Self.line(message)) }
        let total = json["total_count"]?.intValue.map(String.init) ?? "unknown"
        let hasMore = json["has_more"]?.boolValue ?? false
        let next = json["next_cursor"]?.stringValue ?? "none"
        print("count=\(messages.count) total=\(total) has_more=\(hasMore) next_cursor=\(next)")
    }
}
