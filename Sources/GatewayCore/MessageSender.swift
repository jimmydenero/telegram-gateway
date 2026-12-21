import Foundation
import TDLibClient

/// Sends messages for the `messages:send` scope and for the owner's `tgw send`
/// (docs/api.md "Sending messages"). The one place in the gateway that calls `sendMessage`,
/// and, in MessageActions.swift, the one that forwards, edits, reacts, votes and
/// changes chat settings (docs/api.md "Message and chat actions").
///
/// TDLib answers `sendMessage` at once with a temporary copy of the message (a local id and a
/// `sending_state`); the server's verdict arrives later as `updateMessageSendSucceeded` (with
/// the final id) or `updateMessageSendFailed`. `send` waits for that verdict, up to `timeout`,
/// and returns the final message in the gateway's own format. The daemon passes every TDLib
/// update to `observe` after the monitor has recorded it, so the sent message is already in
/// the event log as `message.new` when `send` returns.
///
/// Never calls `openChat` or `viewMessages`, and never touches the `online` option.
public actor MessageSender {
    /// Telegram's limit on the text of one message, in UTF-16 code units (TDLib's
    /// `message_text_length_max`).
    public static let maxTextLength = 4096
    /// Sends per token per minute (docs/api.md "Rate limits").
    public static let sendsPerMinute = 20
    public static let defaultTimeout: Duration = .seconds(30)

    /// What Telegram said about one message being sent.
    enum Outcome: Sendable {
        case succeeded(JSONBox)
        case failed(code: Int, message: String)
        case timedOut
    }

    private struct Key: Hashable {
        let chatId: Int64
        let localId: Int64
    }

    let grants: Grants
    let translator: Translator
    let telegram: any TelegramControl
    let rateLimiter: RateLimiter
    let clock: any GatewayClock
    let accountId: String?
    let timeout: Duration

    let uploadDirectory: URL?
    private let extraOutboxDirectories: [URL]
    // Prevent reentrant writes comparing the same draft or schedule revision.
    var composing: Set<Int64> = []
    // Keep only IDs for timed-out albums. The durable key stays reserved after eviction.
    var pendingAlbums: [(key: String, parts: [AlbumPart])] = []
    private var uploads: [Key: URL] = [:]
    private var waiting: [Key: CheckedContinuation<Outcome, Never>] = [:]
    /// Verdicts that arrived before `send` started waiting for them (the update stream and
    /// the request's response travel separately). Bounded; oldest first.
    private var early: [(key: Key, outcome: Outcome)] = []

    public init(
        grants: Grants, translator: Translator, telegram: any TelegramControl, rateLimiter: RateLimiter,
        clock: any GatewayClock = SystemClock(), uploadDirectory: URL? = nil, extraOutboxDirectories: [URL] = [],
        accountId: String? = nil, timeout: Duration = MessageSender.defaultTimeout
    ) {
        self.uploadDirectory = uploadDirectory
        self.extraOutboxDirectories = extraOutboxDirectories
        self.grants = grants
        self.translator = translator
        self.telegram = telegram
        self.rateLimiter = rateLimiter
        self.clock = clock
        self.accountId = accountId
        self.timeout = timeout
    }

    /// Removes upload directories left behind by an earlier run (a crash between writing a
    /// file and Telegram's verdict). Only directories older than `cutoff` go, so that a
    /// message TDLib is still resending after a restart keeps its file.
    public nonisolated static func removeStaleUploads(in directory: URL, olderThan cutoff: Date) {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? manager.removeItem(at: entry) }
        }
    }

    /// Sends `text` to `chatId` as the user, optionally as a reply to the message with public
    /// id `replyTo`, and returns the message as Telegram stored it.
    ///
    /// Checks, in order: the `messages:send` scope (`403 insufficient_scope`), that the grant
    /// is still in force (`401 token_revoked`), that the chat is granted and monitored
    /// (`403 chat_not_granted`; for the admin token, monitored), the text
    /// (`400 invalid_request`), the rate limit (`429`), a live Telegram session (`503`), and
    /// for a reply that its target exists (`404 reply_target_not_found`).
    /// Then `502 send_failed` if Telegram refuses, `504 send_timeout` if it does not answer.
    public func send(_ text: String, to chatId: Int64, replyTo: Int64? = nil, as principal: Principal) async throws -> Message {
        var body: JSONObjectValue = ["text": .string(text)]
        if let replyTo { body["reply_to"] = .id(replyTo) }
        return try await send(body, to: chatId, as: principal)
    }

    public func send(_ body: JSONObjectValue, to chatId: Int64, as principal: Principal) async throws -> Message {
        try await checkAccess(.messagesSend, chats: [chatId], as: principal)
        let input = try SendInput(body)
        let replyTo = try ActionInput.replyTarget(body)
        // A file named by `file_path` must already be in `outbox/`; it is checked before anything is written.
        let kind = input.kind
        var source: (url: URL, bytes: Int64)?
        if let named = input.sourcePath { source = try outboxFile(named, kind: kind) }
        // A reply's target is checked before any file is written or moved out of `outbox/`, so a
        // refused reply leaves the app's file where it was. It counts against the rate limit like
        // any send that reaches Telegram.
        var live: (any TDLibRequesting)?
        if let replyTo {
            let tdlib = try await limitAndRequireLive(principal)
            try await MessageSender.requireReplyTarget(replyTo, in: chatId, tdlib: tdlib)
            live = tdlib
        }
        // A round video note leaving out its duration or length is measured from its file
        // first, so that a file that is not a readable video costs no rate limit (unless the
        // send is a reply, whose target was checked above).
        var file: URL?
        var content = input.content
        var wait = timeout
        if input.data != nil || source != nil {
            guard let uploadDirectory else { throw APIError.internalError("Upload directory is not configured") }
            let directory = uploadDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let path = directory.appendingPathComponent(input.fileName)
            do {
                if let data = input.data {
                    try data.write(to: path)
                } else if let source {
                    // Moved, not copied: `outbox/` is beside `uploads/` in the data directory, so this is a rename.
                    try FileManager.default.moveItem(at: source.url, to: path)
                    wait = MessageSender.fileWait(bytes: source.bytes, base: timeout)
                }
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            } catch { try? FileManager.default.removeItem(at: directory); throw error }
            file = directory
            var nested = content[input.fileField] as? JSONObject ?? [:]
            nested[input.fileField] = ["@type": "inputFileLocal", "path": path.path]
            if input.measuresVideoNote {
                do {
                    let measured = try await VideoNoteMeasure.measure(path)
                    if nested["duration"] == nil { nested["duration"] = measured.duration }
                    if nested["length"] == nil { nested["length"] = measured.length }
                } catch { try? FileManager.default.removeItem(at: directory); throw error }
            }
            content[input.fileField] = nested
        }
        let tdlib: any TDLibRequesting
        if let live { tdlib = live } else {
            do { tdlib = try await limitAndRequireLive(principal) }
            catch { if let file { try? FileManager.default.removeItem(at: file) }; throw error }
        }
        var fields: JSONObject = [
            "chat_id": chatId, "input_message_content": content,
            "options": ["@type": "messageSendOptions", "disable_notification": input.silent],
        ]
        if let replyTo {
            fields["reply_to"] = ["@type": "inputMessageReplyToMessage", "message_id": MessageId.toInternal(replyTo)] as JSONObject
        }
        let pending: JSONObject
        do {
            try await checkAccess(.messagesSend, chats: [chatId], as: principal)
            pending = try await tdlib.request("sendMessage", fields).object
        } catch {
            if let file { try? FileManager.default.removeItem(at: file) }
            if let error = error as? TDLibError { throw MessageSender.apiError(code: error.code, message: error.message) }
            throw error
        }
        return try await settle(JSONBox(pending), chatId: chatId, upload: file, wait: wait)
    }

    /// Checks that the message a send replies to exists in the chat, and throws
    /// `404 reply_target_not_found` if it does not. TDLib does not refuse a reply to a message
    /// it cannot find: it sends the message without the reply. `getMessage` asks Telegram's
    /// servers when the message is not in TDLib's local cache, and leaves it in that cache for
    /// the `sendMessage` that follows. It neither opens the chat nor marks anything read.
    static func requireReplyTarget(_ messageId: Int64, in chatId: Int64, tdlib: any TDLibRequesting) async throws {
        let target: JSONObject
        do {
            target = try await tdlib.request("getMessage", ["chat_id": chatId, "message_id": MessageId.toInternal(messageId)]).object
        } catch let error as TDLibError {
            if error.code == 404 || ["MESSAGE_ID_INVALID", "Invalid message identifier", "Message not found"].contains(where: { error.message.contains($0) }) {
                throw APIError.replyTargetNotFound(chatId: chatId, messageId: messageId)
            }
            throw MessageSender.apiError(code: error.code, message: error.message)
        }
        // A copy still being sent (or that failed to send) has only a local id; TDLib would drop the reply to it too.
        guard target.int64("id") == MessageId.toInternal(messageId), target.object("sending_state") == nil else {
            throw APIError.replyTargetNotFound(chatId: chatId, messageId: messageId)
        }
    }

    /// How long a send of a file of `bytes` named by `file_path` waits for Telegram's verdict:
    /// TDLib uploads it before Telegram confirms, so the usual wait plus a second for every
    /// 250 KB, at most 30:00.
    public static func fileWait(bytes: Int64, base: Duration = defaultTimeout) -> Duration {
        min(.seconds(30 * 60), base + .seconds(Double(max(0, bytes)) / 250_000))
    }

    /// The file `path` names, checked: a regular file (not a link) directly or deeper inside the
    /// gateway's `outbox/`, 1 byte to `ActionInput.maxFileBytes`. Any other path is refused with
    /// `400 invalid_request` (field `media.file_path`), so an app can send only what it put there.
    func outboxFile(_ path: String, kind: String) throws -> (url: URL, bytes: Int64) {
        guard let uploadDirectory else { throw APIError.internalError("Upload directory is not configured") }
        let outboxes = ([MessageSender.outbox(besides: uploadDirectory)] + extraOutboxDirectories).map {
            $0.resolvingSymlinksInPath().standardizedFileURL.path
        }
        let url = URL(filePath: path).standardizedFileURL
        let resolved = url.resolvingSymlinksInPath().path
        let manager = FileManager.default
        // The prefix is checked on the resolved path (a link anywhere on the way out is refused), and the file itself
        // must be a regular file, not a link (`attributesOfItem` does not follow one).
        guard outboxes.contains(where: { resolved.hasPrefix($0 + "/") }),
              let attributes = try? manager.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value else {
            throw APIError.invalidRequest("media.file_path", "must be a file in the gateway's outbox folder")
        }
        guard size > 0 else { throw APIError.invalidRequest("media.file_path", "is empty") }
        guard size <= ActionInput.maxFileBytes else { throw APIError.fileTooLarge(max: ActionInput.maxFileBytes) }
        if kind == "video_note" {
            let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle in defer { try? handle.close() }; return try? handle.read(upToCount: 8) } ?? Data()
            guard head.count == 8, head.subdata(in: 4..<8) == Data("ftyp".utf8) else { throw APIError.invalidRequest("media.file_path", "video_note must be an MP4 file") }
        }
        return (url, size)
    }

    /// `outbox/` beside `uploads/` in the data directory (Paths.outbox).
    public nonisolated static func outbox(besides uploads: URL) -> URL {
        uploads.deletingLastPathComponent().appendingPathComponent("outbox", isDirectory: true)
    }

    func settle(_ box: JSONBox, chatId: Int64, upload: URL? = nil, wait: Duration? = nil) async throws -> Message {
        let confirmed = try await confirm(box, chatId: chatId, upload: upload, wait: wait)
        return try await translator.translateMessage(confirmed).message
    }

    /// The composer needs the native scheduling state and the unshifted scheduled id.
    func confirm(_ box: JSONBox, chatId: Int64, upload: URL? = nil, wait: Duration? = nil) async throws -> JSONBox {
        let pending = box.object
        guard let localId = pending.int64("id") else {
            if let upload { try? FileManager.default.removeItem(at: upload) }
            throw APIError.internalError("sendMessage returned a message without an id")
        }
        let key = Key(chatId: pending.int64("chat_id") ?? chatId, localId: localId)
        if let upload { uploads[key] = upload }
        let outcome: Outcome
        switch pending.object("sending_state")?.type {
        case nil:
            outcome = .succeeded(JSONBox(pending))
        case "messageSendingStateFailed":
            let error = pending.object("sending_state")?.object("error")
            outcome = .failed(code: error?.int("code") ?? 0, message: error?.string("message") ?? "")
        default:
            outcome = await verdict(for: Key(chatId: pending.int64("chat_id") ?? chatId, localId: localId), wait: wait ?? timeout)
        }

        switch outcome {
        case .succeeded(let message):
            cleanUpload(key)
            return message
        case .failed(let code, let message):
            cleanUpload(key)
            throw MessageSender.apiError(code: code, message: message)
        case .timedOut:
            throw APIError.sendTimeout(chatId: chatId, after: wait ?? timeout)
        }
    }

    /// Throws `400 invalid_request` (field `text`) for empty or over-long text.
    public static func validate(text: String) throws {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw APIError.invalidRequest("text", "empty")
        }
        if text.utf16.count > maxTextLength {
            var error = APIError.invalidRequest("text", "too_long")
            error.details["max_length"] = .number(Double(maxTextLength))
            throw error
        }
    }

    /// Telegram's refusal as the API reports it: a flood wait (TDLib code 429, "Too Many
    /// Requests: retry after N") is `429 rate_limited`, anything else `502 send_failed`.
    static func apiError(code: Int, message: String) -> APIError {
        if let limited = APIError.floodWait(code: code, message: message) { return limited }
        return APIError.sendFailed(reason: message, telegramCode: code)
    }

    /// Takes in a TDLib update. Only the outcome of messages this gateway sent matters here;
    /// everything else is ignored.
    public func observe(_ update: JSONBox) {
        let object = update.object
        switch object.type {
        case "updateMessageSendSucceeded":
            guard let message = object.object("message"), let chatId = message.int64("chat_id"),
                  let old = object.int64("old_message_id") else { return }
            resolve(Key(chatId: chatId, localId: old), .succeeded(JSONBox(message)))
        case "updateMessageSendFailed":
            guard let chatId = object.object("message")?.int64("chat_id"), let old = object.int64("old_message_id") else { return }
            let error = object.object("error")
            resolve(Key(chatId: chatId, localId: old), .failed(code: error?.int("code") ?? 0, message: error?.string("message") ?? ""))
        case "updateDeleteMessages":
            // TDLib may drop a message it cannot send and report only its deletion.
            guard let chatId = object.int64("chat_id") else { return }
            for id in (object.array("message_ids") ?? []).compactMap(Translator.int64) {
                let key = Key(chatId: chatId, localId: id)
                if waiting[key] != nil || uploads[key] != nil { resolve(key, .failed(code: 0, message: "The message was deleted before it was sent.")) }
            }
        default:
            return
        }
    }

    /// The number of sends waiting for Telegram's verdict (tests).
    public var waitingCount: Int { waiting.count }

    /// A verdict arriving after the timer won is buffered just like one arriving
    /// before the waiter registered. Never guess between conflicting outcomes.
    func lateAlbumMessage(chatId: Int64, localId: Int64) -> JSONBox? {
        let key = Key(chatId: chatId, localId: localId)
        let matches = early.filter { $0.key == key }
        guard matches.count == 1, case .succeeded(let message) = matches.first?.outcome else { return nil }
        return message
    }

    func forgetAlbum(_ key: String, chatId: Int64) {
        guard let index = pendingAlbums.firstIndex(where: { $0.key == key }) else { return }
        for case .waiting(let localId) in pendingAlbums.remove(at: index).parts {
            early.removeAll { $0.key == Key(chatId: chatId, localId: localId) }
        }
    }

    private func verdict(for key: Key, wait timeout: Duration) async -> Outcome {
        if let index = early.firstIndex(where: { $0.key == key }) {
            return early.remove(at: index).outcome
        }
        let clock = clock
        let timer = Task { [weak self] in
            do { try await clock.sleep(for: timeout) } catch { return }
            await self?.resolve(key, .timedOut, keepIfUnclaimed: false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            waiting[key] = continuation
        }
    }

    private func cleanUpload(_ key: Key) {
        if let file = uploads.removeValue(forKey: key) { try? FileManager.default.removeItem(at: file) }
    }

    private func resolve(_ key: Key, _ outcome: Outcome, keepIfUnclaimed: Bool = true) {
        switch outcome { case .timedOut: break; default: cleanUpload(key) }
        if let continuation = waiting.removeValue(forKey: key) {
            continuation.resume(returning: outcome)
        } else if keepIfUnclaimed {
            early.append((key, outcome))
            if early.count > 1024 { early.removeFirst(early.count - 1024) }
        }
    }
}
