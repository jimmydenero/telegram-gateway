import ArgumentParser
import GatewayCore

/// Preview and execution are separate commands. A retry always reuses the original
/// confirmation and cannot silently take a new snapshot of the conversation.
struct DeletionCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "deletion", abstract: "Check Telegram deletion options or apply a confirmed deletion.",
        subcommands: [Options.self, ClearHistory.self, DeleteChat.self, DeleteMessages.self])

    struct Target: ParsableArguments {
        @Option(help: "Exact gateway account id from tgw accounts list.") var account: String
        @Option(help: "Choose self or both.") var scope: String
        @Argument(parsing: .allUnrecognized, help: "Chat id followed by selected message ids for deleteMessages.") var ids: [String] = []

        func run(_ operation: DeletionOperation, confirmation: String? = nil) async throws {
            guard Identifiers.isValidAccountId(account), ["self", "both"].contains(scope),
                  let first = ids.first, let chat = Int64(first), chat != 0,
                  operation == .deleteMessages ? ids.count > 1 : ids.count == 1 else {
                throw ValidationError("Give an account id, scope and chat id. Only deleteMessages takes message ids.")
            }
            var body: JSONObjectValue = ["operation": .string(operation.rawValue), "scope": .string(scope)]
            if ids.count > 1 { body["message_ids"] = .array(ids.dropFirst().map(JSONValue.string)) }
            if let confirmation { body["confirmation"] = .string(confirmation) }
            let verb = confirmation == nil ? "options" : operation.rawValue
            let path = Admin.prefix(accountId: account) + "/chats/\(chat)/deletion/\(verb)"
            let client = try Admin.client()
            let reply = try Admin.check(try await client.send("POST", path, body: .object(body)))
            print(reply.pretty())
            if reply["outcome"] == "partial" { throw CLIError("Acknowledged. Refresh the chat. Do not repeat deletion.") }
        }
    }

    struct Options: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Preview permissions and obtain a one-use confirmation.")
        @OptionGroup var target: Target
        @Option(help: "clearHistory, deleteChat or deleteMessages.") var operation: String
        func run() async throws {
            guard let operation = DeletionOperation(rawValue: operation) else { throw ValidationError("Unknown deletion operation") }
            try await target.run(operation)
        }
    }

    struct ClearHistory: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Clear history and keep the chat.")
        @OptionGroup var target: Target
        @Option(help: "Confirmation from the matching preview.") var confirm: String
        func run() async throws { try await target.run(.clearHistory, confirmation: confirm) }
    }

    struct DeleteChat: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a private conversation and remove it from the chat list.")
        @OptionGroup var target: Target
        @Option(help: "Confirmation from the matching preview.") var confirm: String
        func run() async throws { try await target.run(.deleteChat, confirmation: confirm) }
    }

    struct DeleteMessages: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete only the selected message ids.")
        @OptionGroup var target: Target
        @Option(help: "Confirmation from the matching preview.") var confirm: String
        func run() async throws { try await target.run(.deleteMessages, confirmation: confirm) }
    }
}
