import GatewayCore
import Testing
@testable import tgw

struct CommandProtectionTests {
    @Test func summariesShowProtectionAndTreatOlderRepliesAsProtected() {
        let messages: [JSONValue] = [["protected_content": false], ["protected_content": true], ["id": "4"]]
        for (message, expected) in zip(messages, [false, true, true]) {
            let field = "protected_content=\(expected)"
            #expect(Search.line(message).contains(field))
            for type in ["message.new", "message.edited"] {
                #expect(EventsCommand.line(["type": .string(type), "message": message]).contains(field))
            }
        }
    }
}
