import Foundation
import GatewayCore
import GatewayTestSupport
import HummingbirdTesting
import TDLibClient
import Testing
@testable import tgw

extension ComposerRouteTests {
    private static var destination: [String] { ["--account", "default", "--chat", String(chat)] }

    @Test func largeAlbumFromStandardInputReachesFakeTDLib() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uploads = root.appendingPathComponent("uploads")
        let app = try await App(uploadDirectory: uploads)
        try await app.monitorDefaults()
        await State().configure(app.tdlib, forum: true)
        await app.tdlib.add(message: Self.target())

        let photos = [Data(repeating: 17, count: 2 << 20), Data(repeating: 34, count: 2 << 20)]
        let request: JSONValue = [
            "login_user_id": "11", "topic_id": "42", "reply_to": "71", "silent": true, "idempotency_key": "large",
            "media": [
                ["kind": "photo", "file_name": "one.jpg", "mime_type": "image/jpeg", "caption": "Trip",
                 "data_base64": .string(photos[0].base64EncodedString())],
                ["kind": "photo", "file_name": "two.jpg", "mime_type": "image/jpeg",
                 "data_base64": .string(photos[1].base64EncodedString())],
            ],
        ]
        let input = root.appendingPathComponent("stdin")
        try request.serialized().write(to: input)
        let source = try FileHandle(forReadingFrom: input)
        defer { try? source.close() }

        await app.tdlib.on("sendMessageAlbum") { fields in
            let contents = try #require(fields["input_message_contents"] as? [JSONObject])
            #expect(contents.map(\.type) == ["inputMessagePhoto", "inputMessagePhoto"])
            #expect(contents.first?.object("caption")?.string("text") == "Trip")
            for (item, expected) in zip(contents, photos) {
                let path = try #require(item.object("photo")?.object("photo")?.string("path"))
                #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == expected)
            }
            return ["@type": "messages", "messages": [101, 102].map { Self.sent($0, album: "77").object }]
        }
        let command = try ComposerCommand.parse(["album", "--stdin"] + Self.destination)
        try await app.application.test(.router) { client in
            var confirmed = false
            let response = try await command.execute(source: source, post: { path, body in
                #expect(confirmed)
                #expect(path == Self.path + "album")
                let result = try await client.call(.post, path, token: Self.token, body: body)
                #expect(result.status == 200)
                return result.json
            }, prompt: { preview in
                #expect(preview.utf8.count < 2048)
                #expect(!preview.contains("data_base64"))
                for detail in ["album", "default", String(Self.chat), "11", "42", "71", "one.jpg", "two.jpg", "Trip", "silent"] {
                    #expect(preview.contains(detail))
                }
                confirmed = true
                return "yes"
            })
            #expect(response?["message_ids"] == ["101", "102"])
        }
        #expect(await app.tdlib.requests(ofType: "sendMessageAlbum").count == 1)
        #expect(await app.tdlib.requests(ofType: "sendMessage").isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: uploads.path).isEmpty)
    }

    @Test func readsNeedAdminAndEveryWriteCanBeDeclined() async throws {
        let app = try await App()
        try await app.monitorDefaults()
        await State().configure(app.tdlib)
        let (_, grant) = try await app.makeGrant(scopes: [.messagesRead, .messagesSend], chats: .list([Self.chat]))
        try await app.application.test(.router) { client in
            for action in ["capabilities", "list", "draft"] {
                let command = try ComposerCommand.parse([action, #"{"login_user_id":"11"}"#] + Self.destination)
                let result = try await command.execute(source: .nullDevice, post: { path, body in
                    let denied = try await client.call(.post, path, token: grant, body: body)
                    #expect(denied.status == 403)
                    return try await client.call(.post, path, token: Self.token, body: body).json
                }, prompt: { _ in Issue.record("Read asked for confirmation"); return "no" })
                #expect(result?["action"] == .string(action))
            }
        }
        let photo: JSONValue = ["kind": "photo", "file_name": "a.jpg", "mime_type": "image/jpeg", "data_base64": "AQI="]
        let changes: [(String, JSONObjectValue)] = [
            ("schedule", ["text": "Later", "send_at": 1790000120]),
            ("update", ["id": "item", "revision": "r", "send_at": 1790000240]),
            ("cancel", ["id": "item", "revision": "r"]),
            ("save_draft", ["revision": "d", "text": "New draft"]),
            ("save_draft", ["revision": "d", "text": ""]),
            ("album", ["media": [photo, photo]]),
            ("send", ["text": "Hi", "topic_id": "42"]),
        ]
        for (action, fields) in changes {
            var body = fields
            body["login_user_id"] = "11"
            body["idempotency_key"] = "write"
            let command = try ComposerCommand.parse([action, JSONValue.object(body).serializedString()] + Self.destination)
            var asked = false
            let result = try await command.execute(source: .nullDevice, post: { _, _ in
                Issue.record("Declined write reached the gateway")
                return .null
            }, prompt: { question in
                #expect(question.contains(action) && question.contains("11") && question.contains(String(Self.chat)))
                #expect(!question.contains("AQI="))
                asked = true
                return "no"
            })
            #expect(asked && result == nil)
        }
    }

    @Test func standardInputIsBoundedAndCannotSupplyConfirmation() async throws {
        #expect(throws: (any Error).self) { try ComposerCommand.parse(["album", "{}", "--stdin"] + Self.destination) }
        #expect(throws: (any Error).self) { try ComposerCommand.parse(["album"] + Self.destination) }
        let command = try ComposerCommand.parse(["save_draft", "--stdin"] + Self.destination)
        for text in ["{}\nyes\n", "{}" + String(repeating: " ", count: 64 * 1024)] {
            let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: input) }
            try Data(text.utf8).write(to: input)
            let source = try FileHandle(forReadingFrom: input)
            defer { try? source.close() }
            await #expect(throws: (any Error).self) {
                try await command.execute(source: source, post: { _, _ in
                    Issue.record("Invalid input reached the gateway")
                    return .null
                }, prompt: { _ in Issue.record("Invalid input prompted"); return "yes" })
            }
            #expect(try source.offset() <= 64 * 1024 + 1)
        }
    }
}
