import ArgumentParser
import Foundation
import GatewayCore

struct ComposerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "composer", abstract: "Manage scheduled messages, drafts, albums and forum sends.",
        discussion: "Pass a JSON object including login_user_id. Writes require idempotency_key. See docs/composer.md."
    )

    @Argument var action: String
    @Argument var input: String
    @Option var account: String
    @Option(parsing: .unconditional) var chat: Int64
    @Flag(name: .shortAndLong) var yes = false

    func run() async throws {
        guard Identifiers.isValidAccountId(account), let operation = ComposerAction(rawValue: action),
              let body = try JSONValue.parse(input).objectValue else { throw ValidationError("Invalid account, action or JSON object.") }
        if operation.writes && !yes {
            let preview = "\(action) as \(account) in chat \(chat)\n\(JSONValue.object(body).pretty())"
            guard ["y", "yes"].contains(try Prompt.line("\(preview)\nContinue? [y/N] ").lowercased()) else { return }
        }
        let path = Admin.prefix(accountId: account) + "/chats/\(chat)/composer/\(action)"
        let client = try Admin.client()
        print(try Admin.check(try await client.send("POST", path, body: .object(body))).pretty())
    }
}
