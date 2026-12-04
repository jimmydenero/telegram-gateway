import AVFoundation
import CoreVideo
import Foundation
import GatewayCore
import GatewayTestSupport
import TDLibClient
import Testing

/// Round video notes (`media.kind` `video_note`): TDLib's `inputMessageVideoNote` with a
/// duration and a side length, measured from the file when the request leaves them out.
@Suite struct VideoNoteTests {
    typealias Setup = ActionTests.Setup

    /// A real H.264 MP4 of `width` × `height` pixels lasting `seconds`, written with AVFoundation.
    static func mp4(width: Int, height: Int, seconds: Int) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tgw-note-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<max(1, seconds * 2) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            let pool = try #require(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            if let base = CVPixelBufferGetBaseAddress(pixels) { memset(base, Int32(frame * 40 % 256), CVPixelBufferGetDataSize(pixels)) }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 2)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return try Data(contentsOf: url)
    }

    static func media(_ data: Data, extra: JSONObjectValue = [:]) -> JSONValue {
        var media: JSONObjectValue = ["kind": "video_note", "file_name": "Video note.mp4", "mime_type": "video/mp4", "data_base64": .string(data.base64EncodedString())]
        for (key, value) in extra { media[key] = value }
        return .object(media)
    }

    /// Enough of an MP4's first box for the gateway's own check; not a playable video.
    static let ftypOnly = Data([0, 0, 0, 16]) + Data("ftypisom".utf8) + Data([0, 0, 2, 0])

    @Test(arguments: [(480, 480, 2, 480), (720, 480, 1, 480), (1000, 1000, 3, 640)])
    func sendsARoundVideoNoteMeasuredFromTheFile(_ width: Int, _ height: Int, _ seconds: Int, _ length: Int) async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.directory) }
        let data = try await Self.mp4(width: width, height: height, seconds: seconds)
        await s.core.tdlib.on("sendMessage") { request in
            let content = try #require(request.object("input_message_content"))
            #expect(content.type == "inputMessageVideoNote")
            #expect(content["caption"] == nil)
            let note = try #require(content.object("video_note"))
            #expect(note.type == "inputVideoNote")
            #expect(note.int("duration") == seconds)
            #expect(note.int("length") == length)
            let file = try #require(note.object("video_note"))
            #expect(file.type == "inputFileLocal")
            #expect(try Data(contentsOf: URL(fileURLWithPath: try #require(file.string("path")))) == data)
            return Fixtures.sentMessage(chatId: Fixtures.channelId, id: 1530, text: "").object
        }
        let result = try await s.sender.send(["text": "", "media": Self.media(data)], to: Fixtures.channelId, as: .admin)
        #expect(result.id == 1530)
        #expect(await s.core.tdlib.requests(ofType: "sendMessage").count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.directory.path).isEmpty)
    }

    @Test func givenDurationAndLengthAreSentAsGiven() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.directory) }
        await s.core.tdlib.on("sendMessage") { _ in Fixtures.sentMessage(chatId: Fixtures.channelId, id: 1530, text: "").object }
        _ = try await s.sender.send(["media": Self.media(Self.ftypOnly, extra: ["duration": 7, "length": 384])], to: Fixtures.channelId, as: .admin)
        let note = try #require(await s.core.tdlib.requests(ofType: "sendMessage").last?.object.object("input_message_content")?.object("video_note"))
        #expect(note.int("duration") == 7)
        #expect(note.int("length") == 384)
    }

    @Test func anAppNeedsMessagesSendAndTheChat() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.directory) }
        await s.core.tdlib.on("sendMessage") { _ in Fixtures.sentMessage(chatId: Fixtures.channelId, id: 1530, text: "").object }
        let body: JSONObjectValue = ["media": Self.media(Self.ftypOnly, extra: ["duration": 3, "length": 240])]
        let (reader, _) = try await s.core.makeGrant(scopes: [.messagesRead])
        #expect(await apiError { try await s.sender.send(body, to: Fixtures.channelId, as: .app(reader)) }?.code == "insufficient_scope")
        let (writer, _) = try await s.core.makeGrant(scopes: [.messagesSend])
        #expect(await apiError { try await s.sender.send(body, to: Fixtures.groupId, as: .app(writer)) }?.code == "chat_not_granted")
        #expect(await s.core.tdlib.requests(ofType: "sendMessage").isEmpty)
        _ = try await s.sender.send(body, to: Fixtures.channelId, as: .app(writer))
        #expect(await s.core.tdlib.requests(ofType: "sendMessage").count == 1)
    }

    @Test func refusesWhatTelegramWouldNotShowRound() async throws {
        let s = try await Setup()
        defer { try? FileManager.default.removeItem(at: s.directory) }
        let mp4 = try await Self.mp4(width: 240, height: 240, seconds: 1)
        let long = try await Self.mp4(width: 240, height: 240, seconds: 61)
        let cases: [(JSONObjectValue, String)] = [
            (["media": Self.media(mp4, extra: ["caption": "hello"])], "caption"),
            (["text": "hello", "media": Self.media(mp4)], "caption"),
            (["media": Self.media(mp4, extra: ["mime_type": "video/quicktime"])], "mime_type"),
            (["media": Self.media(Data("not a video".utf8))], "media.data_base64"),
            (["media": Self.media(Self.ftypOnly)], "media.data_base64"),
            (["media": Self.media(long)], "media.duration"),
            (["media": Self.media(mp4, extra: ["duration": 61])], "media.duration"),
            (["media": Self.media(mp4, extra: ["length": 0])], "media.length"),
            (["media": Self.media(mp4, extra: ["length": 641])], "media.length"),
            (["media": Self.media(mp4, extra: ["width": 240])], "media.width"),
            (["media": Self.media(mp4, extra: ["waveform": "AQI="])], "media.waveform"),
        ]
        for (body, field) in cases {
            let error = await apiError { try await s.sender.send(body, to: Fixtures.channelId, as: .admin) }
            #expect(error?.status == 400 && error?.code == "invalid_request" && error?.details["field"] == .string(field), "expected \(field)")
        }
        #expect(await s.core.tdlib.requests(ofType: "sendMessage").isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: s.directory.path)) ?? []).isEmpty)
        // A refused note spends no rate limit.
        for _ in 0..<MessageSender.sendsPerMinute { _ = await apiError { try await s.sender.send(["media": Self.media(Self.ftypOnly)], to: Fixtures.channelId, as: .admin) } }
        try await s.run("react")
    }
}
