import ArgumentParser
import Foundation
import GatewayCore

struct ComposerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "composer", abstract: "Manage scheduled messages, drafts, albums and forum sends.",
        discussion: "Pass a JSON object including login_user_id. Writes require idempotency_key. See docs/composer.md."
    )

    @Argument var action: String
    @Argument(help: "JSON request body. Use --stdin for albums.") var input: String?
    @Flag(help: "Read one JSON object from standard input through EOF.") var stdin = false
    @Option var account: String
    @Option(parsing: .unconditional) var chat: Int64
    @Flag(name: .shortAndLong) var yes = false

    func validate() throws {
        guard stdin == (input == nil) else { throw ValidationError("Give either a JSON argument or --stdin.") }
        guard Identifiers.isValidAccountId(account) else { throw ValidationError("Give an exact account id.") }
    }

    func run() async throws {
        let result = try await execute(source: .standardInput, post: { path, body in
            let client = try Admin.client()
            return try Admin.check(try await client.post(path, body))
        }, prompt: stdin ? Prompt.terminal : Prompt.line)
        if let result { print(result.pretty()) }
    }

    func execute(source: FileHandle, post: (String, JSONValue) async throws -> JSONValue,
                 prompt: (String) throws -> String) async throws -> JSONValue? {
        guard let operation = ComposerAction(rawValue: action) else { throw ValidationError("Unknown composer action.") }
        let limit = operation == .album ? ActionInput.maxUploadBodyBytes : 64 * 1024
        var data = input.map { Data($0.utf8) } ?? Data()
        // A pipe can return short reads. Stop at the first excess byte, even without EOF.
        if stdin {
            while data.count <= limit,
                  let chunk = try source.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
                data.append(chunk)
            }
        }
        guard data.count <= limit else { throw ValidationError("Request exceeds \(limit) bytes.") }
        guard let body = try JSONValue.parse(data).objectValue else { throw ValidationError("Expected a JSON object.") }
        if operation.writes && !yes {
            let details = try preview(body)
            let question = "\(action) as \(account) in chat \(chat)\n\(details)\nContinue? [y/N] "
            guard ["y", "yes"].contains(try prompt(question).lowercased()) else { return nil }
        }
        let path = Admin.prefix(accountId: account) + "/chats/\(chat)/composer/\(action)"
        return try await post(path, .object(body))
    }

    private func preview(_ body: JSONObjectValue) throws -> String {
        var summary = body
        if let media = body["media"] {
            guard let items = media.arrayValue, (2...10).contains(items.count) else {
                throw ValidationError("Expected 2 to 10 album items.")
            }
            summary["media"] = .array(try items.map { item in
                guard var fields = item.objectValue, let encoded = fields["data_base64"]?.stringValue else {
                    throw ValidationError("Expected inline album media.")
                }
                fields["data_base64"] = nil
                fields["encoded_sha256"] = .string(Identifiers.hash(encoded))
                return .object(fields)
            })
        }
        let details = JSONValue.object(summary).pretty()
        guard details.utf8.count <= 64 * 1024 else { throw ValidationError("Confirmation is too large.") }
        return details
    }
}
