import Foundation
@testable import GatewayCore
import GatewayTestSupport
import TDLibClient
import Testing

struct MessageProtectionTests {
    private let chat = Fixtures.groupId

    private func message(_ id: Int64, canSave: Bool?, editDate: Int = 0) -> JSONBox {
        Fixtures.message(chatId: chat, id: id, sender: Fixtures.chatSender(chat), editDate: editDate,
                         content: Fixtures.textContent("sample"), canBeSaved: canSave)
    }

    @Test func historyAndSearchRequireExplicitSavePermission() async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let translator = Translator(tdlib: fake)
        await fake.add(message: message(3, canSave: true))
        await fake.add(message: message(2, canSave: false))
        await fake.add(message: message(1, canSave: nil))
        let history = try await translator.history(chatId: chat, fromInternalId: 0, offset: 0, limit: 3)
        let around = try await translator.historyAround(chatId: chat, aroundPublicId: 2, limit: 3)
        let global = try await translator.searchMessages(query: "sample", allowedChatIds: [chat])
        let local = try await translator.searchChatMessages(chatId: chat, query: "sample")
        for page in [history, around.messages, global.messages, local.messages] {
            #expect(page.map { $0.message.json["protected_content"] } == [false, true, true])
            #expect(page.allSatisfy { $0.message.json["can_be_saved"] == nil })
        }
        #expect(await fake.requests(ofType: "getMessageProperties").isEmpty)
    }

    @Test func newAndEditedEventsKeepTheirOwnProtectionOnReplay() async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let translator = Translator(tdlib: fake)
        let updates = try await translator.translate(update: Fixtures.updateNewMessage(message(4, canSave: true)))
        guard case .messageNew(let original) = updates.first else { Issue.record("missing new message"); return }
        await fake.add(message: message(4, canSave: false, editDate: 1_790_000_005))
        let edits = try await translator.translate(update: Fixtures.updateMessageEdited(chatId: chat, id: 4, editDate: 1_790_000_005))
        guard case .messageEdited(let edit) = edits.first else { Issue.record("missing edit"); return }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        for (type, tm, expected) in [(EventType.messageNew, original, false), (.messageEdited, edit, true)] {
            let data = try encoder.encode(EventPayload.message(tm.message))
            let payload = try decoder.decode(EventPayload.self, from: data)
            let event = Event(type: type, occurredAt: tm.message.date, recordedAt: tm.message.date, chat: tm.chat.summary, payload: payload)
            #expect(event.json()["message"]?["protected_content"] == .bool(expected))
        }
        // Recreate a message stored before the field existed, starting with a permissive record.
        var old = try #require(JSONSerialization.jsonObject(with: encoder.encode(original.message)) as? JSONObject)
        old.removeValue(forKey: "storedProtectedContent")
        let restored = try decoder.decode(Message.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(restored.json["protected_content"] == true)
        #expect(restored.id == 4 && restored.text == "sample")
    }

    @Test func invalidPermissionAndConflictingRestrictionsFailClosed() async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let translator = Translator(tdlib: fake)
        let ordinary = message(5, canSave: true)
        let restrictions: [JSONObject] = [
            ["can_be_saved": NSNull()], ["can_be_saved": "true"], ["can_be_saved": NSNumber(value: 1)],
            ["has_protected_content": true], ["has_protected_content_by_current_user": true],
            ["has_protected_content_by_other_user": true], ["ephemeral_content": ["can_be_saved": false]],
            ["self_destruct_type": ["@type": "messageSelfDestructTypeImmediately"]],
            ["content": ["@type": "messagePhoto", "is_secret": true] as JSONObject],
        ]
        for fields in restrictions {
            let box = JSONBox(ordinary.object.merging(fields) { _, new in new })
            let translated = try await translator.translateMessage(box)
            #expect(translated.message.protectedContent)
        }
    }

    @Test func chatProtectionOverridesSavingUntilTelegramLiftsIt() async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let translator = Translator(tdlib: fake)
        let ordinary = message(6, canSave: true)
        #expect(try await translator.translateMessage(ordinary).message.protectedContent == false)
        // Reconnect after the chat became protected while updates were unavailable.
        await translator.clearCaches()
        var group = Fixtures.supergroupChat(id: chat, supergroupId: Fixtures.groupSupergroupId, title: "Group", isChannel: false).object
        group["has_protected_content"] = true
        await fake.add(chat: JSONBox(group))
        #expect(try await translator.translateMessage(ordinary).message.protectedContent)
        group["has_protected_content"] = false
        await fake.add(chat: JSONBox(group))
        await translator.clearCaches()
        #expect(try await translator.translateMessage(ordinary).message.protectedContent == false)
        for flag in [true, false] {
            let toggle = JSONBox(["@type": "updateChatHasProtectedContent", "chat_id": chat, "has_protected_content": flag])
            _ = try await translator.translate(update: toggle)
            #expect(try await translator.translateMessage(ordinary).message.protectedContent == flag)
            #expect(try await translator.translateMessage(message(7, canSave: nil)).message.protectedContent)
        }
    }

    @Test func incompleteSnapshotsAndNumericZeroCannotReleaseProtection() async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let translator = Translator(tdlib: fake)
        let ordinary = message(8, canSave: true)
        var group = Fixtures.supergroupChat(id: chat, supergroupId: Fixtures.groupSupergroupId, title: "Group", isChannel: false).object
        group["has_protected_content"] = true
        await fake.add(chat: JSONBox(group))
        _ = try await translator.translate(update: Fixtures.updateNewChat(JSONBox(group)))
        #expect(try await translator.translateMessage(ordinary).message.protectedContent)
        for value: Any? in [nil, NSNull(), "false", NSNumber(value: 0)] {
            group["has_protected_content"] = value
            _ = try await translator.translate(update: Fixtures.updateNewChat(JSONBox(group)))
            #expect(try await translator.translateMessage(ordinary).message.protectedContent)
        }
        let toggle = JSONBox(["@type": "updateChatHasProtectedContent", "chat_id": chat, "has_protected_content": NSNumber(value: 0)])
        _ = try await translator.translate(update: toggle)
        #expect(try await translator.translateMessage(ordinary).message.protectedContent)
        group.removeValue(forKey: "has_protected_content")
        let known = try await translator.chatInfo(chat)
        let revision = await translator.beginDeletionRefresh(chat)
        let state = await translator.refreshAfterDeletion(chat, JSONBox(group), ifUnchanged: revision)
        #expect(state != nil)
        // Restore only the identity so a second getChat cannot mask the deletion snapshot.
        await translator.seedChatIfMissing(known)
        #expect(try await translator.translateMessage(ordinary).message.protectedContent)
        await fake.add(chat: JSONBox(group))
        await translator.clearCaches()
        #expect(try await translator.translateMessage(ordinary).message.protectedContent)
    }

    @Test(arguments: [true, false])
    func liveToggleWinsOverDelayedChatSnapshot(_ live: Bool) async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let client = InterleavingClient(fake)
        let translator = Translator(tdlib: client)
        let ordinary = message(9, canSave: true)
        var group = Fixtures.supergroupChat(id: chat, supergroupId: Fixtures.groupSupergroupId, title: "Group", isChannel: false).object
        group["has_protected_content"] = !live
        await fake.add(chat: JSONBox(group))
        #expect(try await translator.translateMessage(ordinary).message.protectedContent == !live)
        await translator.clearCaches()
        let toggle = JSONBox(["@type": "updateChatHasProtectedContent", "chat_id": chat, "has_protected_content": live])
        await client.beforeReturning("getChat") {
            _ = try await translator.translate(update: toggle)
        }
        #expect(try await translator.translateMessage(ordinary).message.protectedContent == live)
    }

    @Test(arguments: ["getChat", "getSupergroup"])
    func reconnectDiscardsInFlightPermissionAndChatCache(_ delayed: String) async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let client = InterleavingClient(fake)
        let translator = Translator(tdlib: client)
        let ordinary = message(10, canSave: true)
        await fake.add(message: ordinary)
        await client.beforeReturning(delayed) {
            var group = Fixtures.supergroupChat(id: chat, supergroupId: Fixtures.groupSupergroupId, title: "Protected", isChannel: false).object
            group["has_protected_content"] = true
            await fake.add(chat: JSONBox(group))
            await translator.clearCaches()
        }
        // The interrupted translation has no fresh permission. History must reload the chat.
        #expect(try await translator.translateMessage(ordinary).message.protectedContent)
        let page = try await translator.history(chatId: chat, fromInternalId: 0, offset: 0, limit: 1)
        #expect(page.first?.message.protectedContent == true)
        #expect(page.first?.chat.title == "Protected")
        #expect(await fake.requests(ofType: "getChat").count == 2)
    }

    @Test func delayedDeletionCannotUndoNewerChatProtection() async throws {
        let fake = FakeTDLib()
        await Fixtures.populate(fake)
        let client = InterleavingClient(fake)
        let translator = Translator(tdlib: client)
        let revision = await translator.beginDeletionRefresh(chat)
        let stale = try await client.request("getChat", ["chat_id": chat])
        var group = stale.object
        group["has_protected_content"] = true
        await fake.add(chat: JSONBox(group))
        // Apply the older deletion response while the newer chat lookup resolves its title and members.
        await client.beforeReturning("getSupergroup") {
            let state = await translator.refreshAfterDeletion(chat, stale, ifUnchanged: revision)
            #expect(state != nil)
        }
        _ = try await translator.chatInfo(chat, refresh: true)
        #expect(try await translator.translateMessage(message(11, canSave: true)).message.protectedContent)
    }
}
