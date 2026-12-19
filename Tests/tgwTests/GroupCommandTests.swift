import ArgumentParser
import GatewayCore
import Testing
@testable import tgw

struct GroupCommandTests {
    private final class Client {
        var account = "selected"
        var posts: [(path: String, body: JSONValue?)] = []

        func request(_ method: String, _ path: String, _ body: JSONValue?) async throws -> JSONValue {
            if method == "GET" {
                #expect(path == "/v1/accounts/selected/groups/capabilities")
                return ["version": 1, "account_id": .string(account), "telegram_user_id": "11", "actions": ["leaveGroup"]]
            }
            #expect(method == "POST")
            posts.append((path, body))
            return ["outcome": "left"]
        }
    }

    private let arguments = ["leaveGroup", #"{"chat_id":"-42"}"#, "--account", "selected"]

    // protects: declining the prompt must leave the group untouched.
    @Test func cancelGroupAction() async throws {
        let client = Client()
        let command = try GroupCommand.parse(arguments)
        let result = try await command.execute(request: client.request) { _ in "no" }
        #expect(result == nil)
        #expect(client.posts.isEmpty)
    }

    // protects: even --yes cannot approve a mutation using another account's identity.
    @Test func rejectMismatchedAccount() async throws {
        let client = Client()
        client.account = "default"
        let command = try GroupCommand.parse(arguments + ["--yes"])
        await #expect(throws: CLIError.self) {
            try await command.execute(request: client.request) { _ in "yes" }
        }
        #expect(client.posts.isEmpty)
    }

    // protects: approval applies only to the action, account, Telegram identity and chat shown.
    @Test func confirmSelectedIdentity() async throws {
        let client = Client()
        let command = try GroupCommand.parse(arguments)
        _ = try await command.execute(request: client.request) { prompt in
            #expect(prompt.contains("selected") && prompt.contains("11"))
            #expect(prompt.contains("leaveGroup") && prompt.contains("-42"))
            #expect(client.posts.isEmpty)
            return "yes"
        }
        #expect(client.posts.count == 1)
        let post = try #require(client.posts.first)
        #expect(post.path == "/v1/accounts/selected/groups/leaveGroup")
        #expect(post.body == ["chat_id": "-42", "confirm": "leaveGroup", "telegram_user_id": "11"])
    }
}
