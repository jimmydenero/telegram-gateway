import GatewayCore
import TDLibClient

/// Synthetic private conversation. IDs 11 and 13 cross directions. IDs 12 and
/// 14 are unselected, including the last message that anchors the preview.
public enum DeletionFixtures {
    public static func chat(last: Int64 = 14) -> JSONBox {
        let id = Fixtures.privateChatId
        var chat = Fixtures.privateChat(userId: id, title: "Ada").object
        chat["can_be_deleted_only_for_self"] = true
        chat["can_be_deleted_for_all_users"] = true
        chat["last_message"] = Fixtures.sentMessage(chatId: id, id: last, text: "last").object
        chat["unread_count"] = 1
        return JSONBox(chat)
    }

    public static func install(_ tdlib: FakeTDLib) async {
        let id = Fixtures.privateChatId
        await tdlib.setMe(userId: Fixtures.ownerId, displayName: "Grace")
        await tdlib.add(chat: chat())
        await tdlib.add(message: Fixtures.message(chatId: id, id: 11, sender: Fixtures.userSender(id), content: Fixtures.textContent("received")))
        for message in 12...14 {
            await tdlib.add(message: Fixtures.sentMessage(chatId: id, id: Int64(message), text: "sent"))
        }
        await tdlib.on("getMessageProperties") { request in
            ["@type": "messageProperties", "can_be_deleted_only_for_self": true,
             "can_be_deleted_for_all_users": request.int64("message_id") != MessageId.toInternal(13)]
        }
    }
}
