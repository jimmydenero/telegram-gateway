import Foundation
import TDLibClient

extension MessageSender {
    enum AlbumPart: Sendable {
        case waiting(Int64)
        case confirmed(id: Int64, album: Int64)

        var isWaiting: Bool {
            if case .waiting = self { return true }
            return false
        }
    }

    func composerSend(_ request: ComposerRequest, using client: any TDLibRequesting) async throws -> JSONObjectValue {
        var fields = request.destination
        fields["reply_to"] = request.replyTarget
        var options: JSONObject = ["@type": "messageSendOptions", "disable_notification": request.silent]
        if request.action == .album {
            fields["options"] = options
            return try await album(request, fields: fields, using: client)
        }
        fields["input_message_content"] = try SendInput(request.body).content
        try await verifyWrite(request, using: client)
        if request.action == .schedule {
            options["scheduling_state"] = try await schedulingState(request, using: client).object
        }
        fields["options"] = options
        let pending = try await perform("sendMessage", fields, using: client)
        guard pending.object.int64("chat_id") == request.chat else { throw ComposerAction.unconfirmed }
        let sent = try await confirm(pending, chatId: request.chat)
        if request.action == .schedule {
            let row = try ScheduledText(sent.object, request: request)
            guard row.json["send_at"] == request.body["send_at"], row.json["text"] == request.body["text"],
                  row.reply == request.reply else { throw ComposerAction.unconfirmed }
            return ["message": row.json]
        }
        let id = try request.confirmedId(sent.object, checkReply: true)
        return ["message_ids": .array([.id(id)])]
    }

    private func album(_ request: ComposerRequest, fields: JSONObject,
                       using client: any TDLibRequesting) async throws -> JSONObjectValue {
        guard let uploadDirectory, let media = request.body["media"]?.arrayValue, (2...10).contains(media.count) else {
            throw APIError.invalidRequest("media", "expected 2 to 10 photos or videos")
        }
        let inputs = try media.enumerated().map { index, value in
            let allowed = ["kind", "file_name", "mime_type", "data_base64", "width", "height", "duration", "caption"]
            guard let item = value.objectValue, item.keys.allSatisfy(allowed.contains),
                  index == 0 || item["caption"] == nil, item["kind"] == "photo" || item["kind"] == "video" else {
                throw ComposerAction.unsupported
            }
            return try SendInput(["media": value])
        }

        var directories: [URL] = []
        var dispatched = false
        defer {
            if !dispatched { for directory in directories { try? FileManager.default.removeItem(at: directory) } }
        }
        var contents: [JSONObject] = []
        for input in inputs {
            guard let data = input.data, var file = input.content.object(input.fileField) else { throw ComposerAction.unsupported }
            let directory = uploadDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directories.append(directory)
            let url = directory.appendingPathComponent(input.fileName)
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            file[input.fileField] = ["@type": "inputFileLocal", "path": url.path]
            var content = input.content
            content[input.fileField] = file
            contents.append(content)
        }

        try await verifyWrite(request, media: Set(inputs.map(\.kind)), using: client)
        var payload = fields
        payload["input_message_contents"] = contents
        let batch = try await perform("sendMessageAlbum", payload, using: client)
        dispatched = true
        // A malformed result can still be in flight. Leave those files to stale upload cleanup.
        guard batch.object.type == "messages", let rows = batch.object["messages"] as? [JSONObject], rows.count == inputs.count,
              rows.allSatisfy({ $0.int64("chat_id") == request.chat }),
              Set(rows.compactMap { $0.int64("id") }).count == inputs.count else { throw ComposerAction.unconfirmed }

        // Register every verdict even if another item fails or times out.
        let pending = rows.map(JSONBox.init)
        let parts = try await withThrowingTaskGroup(of: (Int, AlbumPart).self) { group in
            for (index, box) in pending.enumerated() {
                let directory = directories[index]
                group.addTask {
                    do {
                        let sent = try await self.confirm(box, chatId: request.chat, upload: directory)
                        return (index, try request.albumPart(sent, index: index))
                    } catch let error as APIError where error.code == "send_timeout" {
                        guard let localId = box.object.int64("id") else { throw ComposerAction.unconfirmed }
                        return (index, .waiting(localId))
                    }
                }
            }
            var results: [(Int, AlbumPart)] = []
            for try await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
        if parts.contains(where: \.isWaiting), let key = request.key {
            pendingAlbums.append((key, parts))
            if pendingAlbums.count > 128 { pendingAlbums.removeFirst() }
            throw APIError.sendTimeout(chatId: request.chat, after: timeout)
        }
        guard let result = request.albumReceipt(parts) else { throw ComposerAction.unconfirmed }
        return result
    }

    /// Called only after the store has matched the complete original fingerprint.
    /// Leave partial verdicts available for another retry. Never re-dispatch.
    func recoverAlbum(_ request: ComposerRequest, key: String) -> JSONObjectValue? {
        guard let pending = pendingAlbums.first(where: { $0.key == key }) else { return nil }
        var parts = pending.parts
        for (index, part) in parts.enumerated() {
            guard case .waiting(let localId) = part else { continue }
            guard let message = lateAlbumMessage(chatId: request.chat, localId: localId),
                  let confirmed = try? request.albumPart(message, index: index) else { return nil }
            parts[index] = confirmed
        }
        return request.albumReceipt(parts)
    }
}

extension ComposerRequest {
    func albumPart(_ message: JSONBox, index: Int) throws -> MessageSender.AlbumPart {
        let id = try confirmedId(message.object, checkReply: index == 0)
        guard let album = message.object.int64("media_album_id"), album != 0 else { throw ComposerAction.unconfirmed }
        return .confirmed(id: id, album: album)
    }

    func albumReceipt(_ parts: [MessageSender.AlbumPart]) -> JSONObjectValue? {
        var ids: [Int64] = []
        var group: Int64?
        for part in parts {
            guard case .confirmed(let id, let album) = part, group == nil || group == album,
                  !ids.contains(id) else { return nil }
            group = album
            ids.append(id)
        }
        return ["message_ids": .array(ids.map { .id($0) })]
    }

    func confirmedId(_ message: JSONObject, checkReply: Bool) throws -> Int64 {
        guard message.type == "message", let id = message.int64("id"), id > 0, id == MessageId.toInternal(MessageId.toPublic(id)),
              message.int64("chat_id") == chat, matchesTopic(message),
              message.bool("is_outgoing") == true, message.object("sender_id")?.type == "messageSenderUser",
              message.object("sender_id")?.int64("user_id") == login,
              message.object("sending_state") == nil, message.object("scheduling_state") == nil else {
            throw ComposerAction.unconfirmed
        }
        if let reply, checkReply || message.object("reply_to") != nil {
            guard let target = message.object("reply_to"), target.type == "messageReplyToMessage",
                  target.int64("chat_id") == chat, target.int64("message_id") == MessageId.toInternal(reply) else {
                throw ComposerAction.unconfirmed
            }
        }
        return MessageId.toPublic(id)
    }
}
