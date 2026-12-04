import Foundation
import GatewayCore
import GatewayTestSupport
import TDLibClient
import Testing

/// A big file sent by naming it in `outbox/` (`media.file_path`, docs/api.md "Sending a file by path").
@Suite struct FilePathSendTests {
    struct Setup {
        let core: Core
        let sender: MessageSender
        let root: URL
        var uploads: URL { root.appendingPathComponent("uploads") }
        var outbox: URL { root.appendingPathComponent("outbox") }

        init() async throws {
            core = try await Core()
            try await core.monitorDefaults()
            await ActionFixtures.install(core.tdlib)
            root = FileManager.default.temporaryDirectory.appendingPathComponent("tgw-path-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("outbox"), withIntermediateDirectories: true)
            let telegram = FakeTelegram(state: .ready, tdlib: core.tdlib)
            sender = MessageSender(grants: core.grants, translator: core.translator, telegram: telegram, rateLimiter: RateLimiter(clock: core.clock),
                                   clock: core.clock, uploadDirectory: root.appendingPathComponent("uploads"))
        }

        func put(_ name: String, _ data: Data) throws -> URL {
            let url = outbox.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }

        func media(_ path: String) -> JSONObjectValue {
            ["media": ["kind": "video", "file_name": "clip.mov", "mime_type": "video/quicktime", "file_path": .string(path)]]
        }
    }

    // a 2-minute video goes out from the file the app left in outbox/, which never stays behind once Telegram answers
    @Test func sendsTheOutboxFileAndCleansUp() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = try s.put("clip.mov", Data("movie".utf8))
        let final = Fixtures.sentMessage(chatId: Fixtures.channelId, id: 1530, text: "clip")
        await s.core.tdlib.on("sendMessage") { request in
            let file = try #require(request.object("input_message_content")?.object("video")?.object("video"))
            #expect(file.type == "inputFileLocal")
            let path = try #require(file.string("path"))
            #expect(path.hasPrefix(s.uploads.path))
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("movie".utf8))
            return final.object
        }
        let result = try await s.sender.send(s.media(source.path), to: Fixtures.channelId, as: .admin)
        #expect(result.id == 1530)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.uploads.path).isEmpty)
    }

    // an app can't make the gateway send (and so leak to a chat) a file outside its outbox
    @Test func refusesAnyPathOutsideTheOutbox() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let outside = s.root.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outside)
        let link = s.outbox.appendingPathComponent("link.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let empty = try s.put("empty.mov", Data())
        for path in [outside.path, s.outbox.path + "/../secret.txt", link.path, empty.path, "relative.mov", s.outbox.path] {
            #expect(await apiError { try await s.sender.send(s.media(path), to: Fixtures.channelId, as: .admin) }?.code == "invalid_request")
        }
        let both: JSONObjectValue = ["media": ["kind": "video", "file_name": "clip.mov", "mime_type": "video/quicktime", "file_path": .string(empty.path), "data_base64": "YQ=="]]
        #expect(await apiError { try await s.sender.send(both, to: Fixtures.channelId, as: .admin) }?.code == "invalid_request")
        #expect(await s.core.tdlib.requests(ofType: "sendMessage").isEmpty)
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    // a big upload isn't reported as a timeout (and resent twice) while TDLib is still uploading it
    @Test func aBigFileWaitsLongerForTelegram() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let source = s.outbox.appendingPathComponent("big.mov")
        #expect(FileManager.default.createFile(atPath: source.path, contents: nil))
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 25_000_000)
        try handle.close()
        #expect(MessageSender.fileWait(bytes: 25_000_000) == .seconds(130))
        #expect(MessageSender.fileWait(bytes: 2_000_000_000) == .seconds(1800))
        let task = Task { try await s.sender.send(s.media(source.path), to: Fixtures.channelId, as: .admin) }
        try await s.core.clock.waitForSleepers(1)
        s.core.clock.advance(by: .seconds(100))
        let final = Fixtures.sentMessage(chatId: Fixtures.channelId, id: 1531, text: "big")
        await s.sender.observe(Fixtures.updateMessageSendSucceeded(final, oldMessageId: Fixtures.localMessageId(1)))
        #expect(try await task.value.id == 1531)
    }
}
