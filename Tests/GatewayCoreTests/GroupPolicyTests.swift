import Testing
import TDLibClient
@testable import GatewayCore

@Suite struct GroupPolicyTests {
    // protects: Telegram restrictions and uneditable administrators can't be bypassed with a forged promotion.
    @Test func limitsDelegationAndProtectsOwner() throws {
        let admin: JSONObject = ["@type": "chatMemberStatusAdministrator",
                                 "rights": ["can_promote_members": true, "can_restrict_members": true]]
        let policy = try GroupPolicy(basic: false, id: 5, me: 1,
                                     group: ["id": 5, "is_channel": false, "status": admin],
                                     defaults: [:], principal: .admin)
        let member = ["@type": "chatMemberStatusMember"]
        #expect(throws: APIError.self) {
            try policy.newStatus(["role": "admin", "rights": ["can_delete_messages"]], user: 2, current: member)
        }
        for status: JSONObject in [admin, ["@type": "chatMemberStatusCreator"], ["@type": "chatMemberStatusLeft"]] {
            #expect(!policy.canRemove(2, status))
            #expect(!policy.canChangeRole(2, status))
        }
        #expect(!policy.canRemove(1, member))
        #expect(!policy.canChangeRole(1, member))
        let restricted: JSONObject = ["@type": "chatMemberStatusRestricted", "is_member": true, "permissions": ["can_invite_users": false]]
        let limited = try GroupPolicy(basic: false, id: 5, me: 1, group: ["id": 5, "is_channel": false, "status": restricted],
                                      defaults: ["can_invite_users": true], principal: .admin)
        #expect(Set(limited.actions) == [.getGroup, .leaveGroup])
    }

    // protects: a basic group cannot silently grant all privileges when the person chose just one, or lose its owner.
    @Test func basicGroupsRequireAllRights() throws {
        let group: JSONObject = ["id": 5, "is_active": true, "status": ["@type": "chatMemberStatusCreator", "is_member": true] as JSONObject]
        let owner = try GroupPolicy(basic: true, id: 5, me: 1, group: group, defaults: [:], principal: .admin)
        #expect(!owner.actions.contains(.leaveGroup))
        let member = ["@type": "chatMemberStatusMember"]
        #expect(throws: APIError.self) {
            try owner.newStatus(["role": "admin", "rights": ["can_change_info"]], user: 2, current: member)
        }
        let promoted = try owner.newStatus(["role": "admin", "rights": ["all"]], user: 2, current: member)
        #expect(promoted.type == "chatMemberStatusAdministrator")
        let demoted = try owner.newStatus(["role": "member"], user: 2,
                                          current: ["@type": "chatMemberStatusAdministrator", "can_be_edited": true])
        #expect(demoted.type == "chatMemberStatusMember")
    }
}
