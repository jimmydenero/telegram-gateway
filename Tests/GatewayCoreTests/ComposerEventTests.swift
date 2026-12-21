import GatewayCore
import GatewayTestSupport
import TDLibClient
import Testing

@Suite struct ComposerEventTests {
    // A scheduled copy is still private even after Telegram confirms its queue entry.
    @Test func scheduledCopiesStayOutOfTheEventLog() async throws {
        let fake = FakeTDLib()
        let translator = Translator(tdlib: fake)
        let message = JSONBox([
            "@type": "message", "id": 12, "chat_id": 10, "edit_date": 100,
            "scheduling_state": ["@type": "messageSchedulingStateSendAtDate", "send_date": 1_900_000_000] as JSONObject,
        ])
        await fake.add(message: message)
        for type in ["updateNewMessage", "updateMessageSendSucceeded", "updateMessageEdited"] {
            let update = JSONBox(["@type": type, "message": message.object, "message_id": 12, "chat_id": 10])
            let events = try await translator.translate(update: update)
            #expect(events.isEmpty)
        }
    }
}
