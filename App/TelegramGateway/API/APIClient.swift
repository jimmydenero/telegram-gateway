import Foundation

/// Everything the menu bar app asks the gateway daemon. `HTTPAPIClient` talks to the real
/// daemon over loopback HTTP; `FakeAPIClient` answers from memory for previews and tests.
/// Method names follow docs/api.md; each doc comment names the endpoint.
protocol APIClient: Sendable {
    // Health and status
    /// `GET /v1/health` (unauthenticated).
    func health() async throws -> Health
    /// `GET /v1/admin/status` or `GET /v1/accounts/{id}/admin/status`.
    func adminStatus(accountId: String?) async throws -> AdminStatus
    /// `POST /v1/admin/reload`: the gateway re-reads `config.json` and starts or recreates its
    /// Telegram session in place. An older gateway answers 404.
    func reload() async throws -> ReloadResult

    // Accounts (multi-account lifecycle)
    /// `GET /v1/accounts`.
    func listAccounts() async throws -> AccountList
    /// `POST /v1/accounts`.
    func createAccount(label: String?) async throws -> AccountEnvelope
    /// `PATCH /v1/accounts/{id}`.
    func updateAccount(id: String, label: String?, primary: Bool?) async throws -> AccountEnvelope
    /// `DELETE /v1/accounts/{id}`.
    func deleteAccount(id: String, force: Bool) async throws

    // Login (docs/api.md "Admin: login")
    /// `GET /v1/admin/auth` or `/v1/accounts/{id}/admin/auth`.
    func auth(accountId: String?) async throws -> AuthInfo
    /// `POST .../admin/auth/qr`: request or refresh a QR login.
    func requestQRLogin(accountId: String?) async throws -> AuthInfo
    /// `POST .../admin/auth/phone`.
    func submitPhoneNumber(_ phoneNumber: String, accountId: String?) async throws -> AuthInfo
    /// `POST .../admin/auth/code`.
    func submitCode(_ code: String, accountId: String?) async throws -> AuthInfo
    /// `POST .../admin/auth/password`.
    func submitPassword(_ password: String, accountId: String?) async throws -> AuthInfo
    /// `POST .../admin/auth/email`.
    func submitEmailAddress(_ email: String, accountId: String?) async throws -> AuthInfo
    /// `POST .../admin/auth/email_code`.
    func submitEmailCode(_ code: String, accountId: String?) async throws -> AuthInfo
    /// `POST .../admin/auth/logout`.
    func logout(accountId: String?) async throws

    // Chats
    /// `GET .../admin/chats?all=true`, following `next_cursor` until `has_more` is false.
    func allChats(accountId: String?) async throws -> [Chat]
    /// `GET .../admin/folders`.
    func folders(accountId: String?) async throws -> [Folder]
    /// `GET .../admin/monitored-chats`.
    func monitoredChats(accountId: String?) async throws -> MonitoredChats
    /// `PUT .../admin/monitored-chats`: replaces the whole monitored set.
    func setMonitoredChats(chatIds: [String], folderIds: [String], accountId: String?) async throws -> MonitoredChats

    // Access requests and grants
    /// `GET .../admin/access-requests` (pending only).
    func accessRequests(accountId: String?) async throws -> [AccessRequest]
    /// `POST .../admin/access-requests/{id}/approve`.
    func approve(requestId: String, selection: GrantChatSelection, scopes: [String]?, accountId: String?) async throws -> Grant
    /// `POST .../admin/access-requests/{id}/deny`.
    func deny(requestId: String, reason: String?, accountId: String?) async throws
    /// `GET .../admin/grants`.
    func grants(accountId: String?) async throws -> [Grant]
    /// `GET .../admin/grants/{id}`.
    func grantDetail(id: String, accountId: String?) async throws -> GrantDetail
    /// `DELETE .../admin/grants/{id}`.
    func revoke(grantId: String, accountId: String?) async throws
    /// `POST .../admin/grants/{id}/webhook/resume`.
    func resumeWebhook(grantId: String, accountId: String?) async throws
    /// `GET .../admin/grants/{id}/deliveries?limit=`.
    func deliveries(grantId: String, limit: Int, accountId: String?) async throws -> [Delivery]
}

extension APIClient {
    func adminStatus() async throws -> AdminStatus { try await adminStatus(accountId: nil) }
    func auth() async throws -> AuthInfo { try await auth(accountId: nil) }
    func requestQRLogin() async throws -> AuthInfo { try await requestQRLogin(accountId: nil) }
    func submitPhoneNumber(_ phoneNumber: String) async throws -> AuthInfo { try await submitPhoneNumber(phoneNumber, accountId: nil) }
    func submitCode(_ code: String) async throws -> AuthInfo { try await submitCode(code, accountId: nil) }
    func submitPassword(_ password: String) async throws -> AuthInfo { try await submitPassword(password, accountId: nil) }
    func submitEmailAddress(_ email: String) async throws -> AuthInfo { try await submitEmailAddress(email, accountId: nil) }
    func submitEmailCode(_ code: String) async throws -> AuthInfo { try await submitEmailCode(code, accountId: nil) }
    func logout() async throws { try await logout(accountId: nil) }
    func allChats() async throws -> [Chat] { try await allChats(accountId: nil) }
    func folders() async throws -> [Folder] { try await folders(accountId: nil) }
    func monitoredChats() async throws -> MonitoredChats { try await monitoredChats(accountId: nil) }
    func setMonitoredChats(chatIds: [String], folderIds: [String]) async throws -> MonitoredChats {
        try await setMonitoredChats(chatIds: chatIds, folderIds: folderIds, accountId: nil)
    }
    func accessRequests() async throws -> [AccessRequest] { try await accessRequests(accountId: nil) }
    func approve(requestId: String, selection: GrantChatSelection, scopes: [String]?) async throws -> Grant {
        try await approve(requestId: requestId, selection: selection, scopes: scopes, accountId: nil)
    }
    func deny(requestId: String, reason: String?) async throws { try await deny(requestId: requestId, reason: reason, accountId: nil) }
    func grants() async throws -> [Grant] { try await grants(accountId: nil) }
    func grantDetail(id: String) async throws -> GrantDetail { try await grantDetail(id: id, accountId: nil) }
    func revoke(grantId: String) async throws { try await revoke(grantId: grantId, accountId: nil) }
    func resumeWebhook(grantId: String) async throws { try await resumeWebhook(grantId: grantId, accountId: nil) }
    func deliveries(grantId: String, limit: Int) async throws -> [Delivery] { try await deliveries(grantId: grantId, limit: limit, accountId: nil) }
}
