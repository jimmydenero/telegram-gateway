import ArgumentParser
import Foundation
import GatewayCore

/// Keep the exact API action and input names so a client can exercise the contract from tgw.
struct GroupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "group", abstract: "Inspect and manage a Telegram group in one account.",
        discussion: "Actions: capabilities, " + GroupAction.allCases.map(\.rawValue).joined(separator: ", ") +
            ". Pass a JSON object as the second argument. See docs/groups.md. Mutations ask first unless --yes."
    )

    @Argument var action: String
    @Argument(help: "JSON fields for the action, without confirm or telegram_user_id.") var input = "{}"
    @Option(help: "Exact gateway account id from tgw accounts list.") var account: String
    @Option(help: "JPEG for updateGroup. The gateway receives bytes only.") var photo: String?
    @Flag(name: .shortAndLong, help: "Confirm this change as the selected account.") var yes = false

    func validate() throws {
        guard Identifiers.isValidAccountId(account) else { throw ValidationError("Give an exact account id.") }
        guard action == "capabilities" || GroupAction(rawValue: action) != nil else { throw ValidationError("Unknown group action.") }
        guard photo == nil || action == GroupAction.updateGroup.rawValue else { throw ValidationError("--photo requires updateGroup.") }
    }

    func run() async throws {
        guard var body = try JSONValue.parse(input).objectValue, body["confirm"] == nil, body["telegram_user_id"] == nil else {
            throw ValidationError("Give a JSON object without confirm or telegram_user_id.")
        }
        let client = try Admin.client()
        let path = Admin.prefix(accountId: account) + "/groups/"
        let capabilities = try Admin.check(try await client.get(path + "capabilities"))
        if action == "capabilities" { print(capabilities.pretty()); return }
        guard capabilities["version"] == 1, capabilities["account_id"] == .string(account),
              capabilities["actions"]?.arrayValue?.contains(.string(action)) == true,
              let user = capabilities["telegram_user_id"]?.stringValue else {
            throw CLIError("This account does not support the requested group action.")
        }
        if action != GroupAction.getGroup.rawValue {
            if let photo {
                guard body["photo_base64"] == nil else { throw ValidationError("Give only one photo.") }
                body["photo_base64"] = .string(try Data(contentsOf: URL(fileURLWithPath: photo)).base64EncodedString())
            }
            if !yes {
                var preview = body
                if preview["photo_base64"]?.stringValue != nil { preview["photo_base64"] = .string(photo ?? "(supplied JPEG)") }
                print("\(action) as \(account) (Telegram user \(user))\n\(JSONValue.object(preview).pretty())")
                guard ["y", "yes"].contains(try Prompt.line("Continue? [y/N] ").lowercased()) else { print("cancelled"); return }
            }
            body["telegram_user_id"] = .string(user)
            body["confirm"] = .string(action)
        }
        print(try Admin.check(try await client.post(path + action, .object(body))).pretty())
    }
}
