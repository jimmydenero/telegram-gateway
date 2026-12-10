import Foundation
import GatewayCore
import GatewayTestSupport
import TDLibClient
import Testing

@Suite struct SearchAndAroundTests {
    /// Global search filters out unallowed chats BEFORE calling `translateMessage`/`getChat`,
    /// loops up to 5 bounded TDLib pages to collect `limit` allowed hits, and withholds
    /// account-wide `total_count` when filtering leaves more pages.
    @Test func globalSearchFiltersBeforeTranslatingAndBoundsPages() async throws {
        let core = try await Core()
        let secretChatId: Int64 = -1005555555555
        await core.tdlib.add(chat: Fixtures.supergroupChat(id: secretChatId, supergroupId: 5555555555, title: "Private Unmonitored", isChannel: false))

        // Page 1: 2 unallowed hits; Page 2: 1 allowed hit + 1 unallowed; Page 3: 1 allowed hit + more available.
        let allowedMsg1 = Fixtures.message(chatId: Fixtures.channelId, id: 501, sender: Fixtures.chatSender(Fixtures.channelId), date: 1_790_000_200, content: Fixtures.textContent("invoice alpha"))
        let allowedMsg2 = Fixtures.message(chatId: Fixtures.channelId, id: 502, sender: Fixtures.chatSender(Fixtures.channelId), date: 1_790_000_100, content: Fixtures.textContent("invoice beta"))
        let hiddenMsg1 = Fixtures.message(chatId: secretChatId, id: 901, sender: Fixtures.userSender(Fixtures.adaId), date: 1_790_000_300, content: Fixtures.textContent("invoice secret 1"))
        let hiddenMsg2 = Fixtures.message(chatId: secretChatId, id: 902, sender: Fixtures.userSender(Fixtures.adaId), date: 1_790_000_250, content: Fixtures.textContent("invoice secret 2"))
        let hiddenMsg3 = Fixtures.message(chatId: secretChatId, id: 903, sender: Fixtures.userSender(Fixtures.adaId), date: 1_790_000_150, content: Fixtures.textContent("invoice secret 3"))

        await core.tdlib.on("searchMessages") { req in
            switch req.string("offset") ?? "" {
            case "":
                return ["@type": "foundMessages", "total_count": 99, "messages": [hiddenMsg1.object, hiddenMsg2.object], "next_offset": "p2"]
            case "p2":
                return ["@type": "foundMessages", "total_count": 99, "messages": [allowedMsg1.object, hiddenMsg3.object], "next_offset": "p3"]
            case "p3":
                return ["@type": "foundMessages", "total_count": 99, "messages": [allowedMsg2.object], "next_offset": "p4"]
            default:
                return ["@type": "foundMessages", "total_count": 99, "messages": [], "next_offset": ""]
            }
        }

        let page = try await core.translator.searchMessages(query: "invoice", offset: "", limit: 2, allowedChatIds: [Fixtures.channelId])
        #expect(page.messages.map(\.message.id) == [501, 502])
        #expect(page.hasMore == true)
        #expect(page.nextCursor == "p4")
        #expect(page.totalCount == nil) // withheld because account-wide count included unallowed hits and hasMore is true

        // Verify getChat was NEVER called for the unallowed chat!
        let getChats = await core.tdlib.requests(ofType: "getChat").compactMap { $0.object.int64("chat_id") }
        #expect(!getChats.contains(secretChatId))
        #expect(getChats.contains(Fixtures.channelId))

        // Verify exact 3 searchMessages requests, and no openChat / viewMessages.
        #expect(await core.tdlib.requests(ofType: "searchMessages").count == 3)
        #expect(await core.tdlib.requests(ofType: "openChat").isEmpty)
        #expect(await core.tdlib.requests(ofType: "viewMessages").isEmpty)
    }

    /// When every TDLib page contains only disallowed hits, the loop stops after 5 bounded pages
    /// and returns the latest `next_offset` so the caller can continue if desired.
    @Test func globalSearchCapsAtFivePagesAndEmptyAllowedSkipsTDLib() async throws {
        let core = try await Core()
        let empty = try await core.translator.searchMessages(query: "invoice", allowedChatIds: [])
        #expect(empty.messages.isEmpty && empty.totalCount == 0 && empty.nextCursor == nil && !empty.hasMore)
        #expect(await core.tdlib.requests(ofType: "searchMessages").isEmpty)

        let hidden = Fixtures.message(chatId: Fixtures.privateChatId, id: 1, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("invoice"))
        await core.tdlib.on("searchMessages") { req in
            let current = Int(req.string("offset") ?? "") ?? 0
            return ["@type": "foundMessages", "total_count": -1, "messages": [hidden.object], "next_offset": String(current + 1)]
        }
        let page = try await core.translator.searchMessages(query: "invoice", limit: 5, allowedChatIds: [Fixtures.channelId])
        #expect(page.messages.isEmpty)
        #expect(page.totalCount == nil)
        #expect(page.hasMore == true)
        #expect(page.nextCursor == "5")
        #expect(await core.tdlib.requests(ofType: "searchMessages").count == 5)
    }

    @Test func perChatSearchPaginationCursorAndUnknownTotal() async throws {
        let core = try await Core()
        let encoded = Translator.encodeSearchCursor(MessageId.toInternal(42))
        #expect(Translator.decodeSearchCursor(encoded) == MessageId.toInternal(42))
        #expect(Translator.decodeSearchCursor("not-a-cursor") == nil)
        #expect(Translator.decodeSearchCursor("c_not_a_number") == nil)

        for id in [10, 20, 30, 40] as [Int64] {
            await core.tdlib.add(message: Fixtures.message(
                chatId: Fixtures.groupId, id: id, sender: Fixtures.userSender(Fixtures.adaId),
                date: 1_790_000_000 + Int(id), content: Fixtures.textContent("release note \(id)")
            ))
        }
        let page1 = try await core.translator.searchChatMessages(chatId: Fixtures.groupId, query: "release", limit: 2)
        #expect(page1.messages.map(\.message.id) == [40, 30])
        #expect(page1.totalCount == 4 && page1.hasMore == true)
        let cursor1 = try #require(page1.nextCursor)
        let from2 = try #require(Translator.decodeSearchCursor(cursor1))
        let page2 = try await core.translator.searchChatMessages(chatId: Fixtures.groupId, query: "release", fromInternalId: from2, limit: 2)
        #expect(page2.messages.map(\.message.id) == [20, 10])
        #expect(page2.hasMore == false && page2.nextCursor == nil)

        // Unknown total_count (-1) maps to nil; cache-boundary empty first page with non-zero next_from_message_id continues cleanly.
        let hit = Fixtures.message(chatId: Fixtures.groupId, id: 10, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("needle"))
        await core.tdlib.on("searchChatMessages") { req in
            if (req.int64("from_message_id") ?? 0) == 0 {
                return ["@type": "foundChatMessages", "total_count": -1, "messages": [], "next_from_message_id": MessageId.toInternal(50)]
            }
            return ["@type": "foundChatMessages", "total_count": -1, "messages": [hit.object], "next_from_message_id": 0]
        }
        let recovered = try await core.translator.searchChatMessages(chatId: Fixtures.groupId, query: "needle", limit: 10)
        #expect(recovered.messages.map(\.message.id) == [10])
        #expect(recovered.totalCount == nil && !recovered.hasMore && recovered.nextCursor == nil)
    }

    @Test func historyAroundNormalBoundariesAndShortPageFollowUp() async throws {
        let core = try await Core()
        for id in 1...10 as ClosedRange<Int64> {
            await core.tdlib.add(message: Fixtures.message(
                chatId: Fixtures.groupId, id: id, sender: Fixtures.userSender(Fixtures.adaId),
                date: 1_790_000_000 + Int(id), content: Fixtures.textContent("msg \(id)")
            ))
        }

        // Middle of chat: newest first, single TDLib call.
        let mid = try await core.translator.historyAround(chatId: Fixtures.groupId, aroundPublicId: 5, limit: 5)
        #expect(mid.messages.map(\.message.id) == [7, 6, 5, 4, 3])
        #expect(mid.hasNewer == true && mid.hasOlder == true)
        #expect(await core.tdlib.requests(ofType: "getChatHistory").count == 1)

        // Newest boundary: hasNewer == false, hasOlder == true.
        let top = try await core.translator.historyAround(chatId: Fixtures.groupId, aroundPublicId: 10, limit: 5)
        #expect(top.messages.map(\.message.id) == [10, 9, 8, 7, 6])
        #expect(top.hasNewer == false && top.hasOlder == true)

        // Oldest boundary: hasOlder == false, hasNewer == true (offset = -2 asks for 2 newer + target).
        let bottom = try await core.translator.historyAround(chatId: Fixtures.groupId, aroundPublicId: 1, limit: 5)
        #expect(bottom.messages.map(\.message.id) == [3, 2, 1])
        #expect(bottom.hasNewer == true && bottom.hasOlder == false)

        // Short page at cache boundary (first call returns only target + older, missing newer side):
        // performs one bounded follow-up to fetch newer messages and merges newest-first.
        await core.tdlib.clearRequests()
        let m4 = Fixtures.message(chatId: Fixtures.groupId, id: 4, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("m4"))
        let m5 = Fixtures.message(chatId: Fixtures.groupId, id: 5, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("m5"))
        let m6 = Fixtures.message(chatId: Fixtures.groupId, id: 6, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("m6"))
        let m7 = Fixtures.message(chatId: Fixtures.groupId, id: 7, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("m7"))
        let m3 = Fixtures.message(chatId: Fixtures.groupId, id: 3, sender: Fixtures.userSender(Fixtures.adaId), content: Fixtures.textContent("m3"))
        let counter = CallCounter()
        await core.tdlib.on("getChatHistory") { _ in
            let n = counter.next()
            if n == 1 {
                return ["@type": "messages", "total_count": 3, "messages": [m5.object, m4.object, m3.object]]
            }
            return ["@type": "messages", "total_count": 3, "messages": [m7.object, m6.object, m5.object]]
        }
        let stitched = try await core.translator.historyAround(chatId: Fixtures.groupId, aroundPublicId: 5, limit: 5)
        #expect(stitched.messages.map(\.message.id) == [7, 6, 5, 4, 3])
        #expect(stitched.hasNewer == true && stitched.hasOlder == true)
        #expect(await core.tdlib.requests(ofType: "getChatHistory").count == 2)

        // Short page missing older side (first call returns only newer + target):
        // performs one bounded follow-up with offset 0 from oldest seen message.
        await core.tdlib.clearRequests()
        let olderCounter = CallCounter()
        await core.tdlib.on("getChatHistory") { _ in
            let n = olderCounter.next()
            if n == 1 {
                return ["@type": "messages", "total_count": 3, "messages": [m7.object, m6.object, m5.object]]
            }
            return ["@type": "messages", "total_count": 2, "messages": [m4.object, m3.object]]
        }
        let stitchedOlder = try await core.translator.historyAround(chatId: Fixtures.groupId, aroundPublicId: 5, limit: 5)
        #expect(stitchedOlder.messages.map(\.message.id) == [7, 6, 5, 4, 3])
        #expect(stitchedOlder.hasNewer == true && stitchedOlder.hasOlder == true)
        #expect(await core.tdlib.requests(ofType: "getChatHistory").count == 2)
        #expect(await core.tdlib.requests(ofType: "openChat").isEmpty)
        #expect(await core.tdlib.requests(ofType: "viewMessages").isEmpty)
    }

    @Test func floodWaitAndSearchPathEncoding() {
        let retry = APIError.floodWait(code: 429, message: "Too Many Requests: retry after 17")
        #expect(retry?.status == 429 && retry?.code == "rate_limited" && retry?.details["retry_after"] == 17)
        #expect(retry?.headers.first?.0 == "Retry-After" && retry?.headers.first?.1 == "17")

        let underscore = APIError.floodWait(code: 429, message: "FLOOD_WAIT_9")
        #expect(underscore?.details["retry_after"] == 9)
        #expect(APIError.floodWait(code: 400, message: "BAD_REQUEST") == nil)

        let path = GatewayClient.searchPath(query: "a+b & c", chatId: "-1001234567890", limit: 250, cursor: "p+1=2")
        #expect(path == "/v1/messages/search?q=a%2Bb%20%26%20c&limit=100&chat_id=-1001234567890&cursor=p%2B1%3D2")
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
