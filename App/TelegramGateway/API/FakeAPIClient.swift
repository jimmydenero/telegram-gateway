import Foundation

/// An in-memory gateway for previews and tests. It behaves like the daemon in docs/api.md
/// closely enough to drive every screen: the login state machine, chat list and folders,
/// the monitored set, access requests turning into grants, revocation, and a QR link that
/// rotates so the QR refresh path is exercised.
actor FakeAPIClient: APIClient {
    /// The situation a preview or test starts in.
    enum Scenario: Sendable {
        /// The daemon is not running: every call fails with `.unreachable`.
        case unreachable
        /// Running, never logged in (`wait_phone_number`).
        case loggedOut
        /// Running, QR displayed.
        case waitingForQR
        /// Running, code sent to a phone.
        case waitingForCode
        /// Running, 2FA password needed.
        case waitingForPassword
        /// Logged in, with chats, one pending request and two grants.
        case loggedIn
        /// Logged in, nothing monitored, no requests, no grants.
        case loggedInEmpty
        /// Logged in, monitoring, apps connected and healthy, nothing waiting for the user.
        case loggedInQuiet
        /// Logged in, but Telegram's connection is down for the moment.
        case reconnecting
        /// Running, but started without a Telegram key: `auth_state` is `unknown` until a
        /// reload (or a restart) picks the key up.
        case telegramDisabled
    }

    /// How `POST /v1/admin/reload` behaves.
    enum ReloadMode: Sendable {
        /// Starts Telegram if it was off.
        case works
        /// The configuration the gateway reads has no key: Telegram stays off.
        case disabled
        /// Claims to have started Telegram, but the session never comes up.
        case stuck
        /// An older gateway without the endpoint: 404.
        case missing
        /// Another reload is running: 409 `reload_in_progress` once, then it works.
        case busyOnce
        /// The gateway could not replace its Telegram session in place: 500.
        case internalError
    }

    private struct AccountSlot {
        var id: String
        var label: String?
        var createdAt: Date
        var authState: AuthState
        var qrCounter = 0
        var authReads = 0
        var phoneHint: String?
        var chats: [Chat]
        var folders: [Folder]
        var monitored: MonitoredChats
        var requests: [AccessRequest]
        var grantsStore: [Grant]
        var headSeq: Int
        var accountInfo: Account?
    }

    private var scenario: Scenario
    private let has2FA: Bool
    private let startedAt = Date().addingTimeInterval(-5 * 3600)
    private var nextGrant = 1
    private var nextAccount = 1
    private var reloadMode = ReloadMode.works
    private(set) var reloadCalls = 0
    private var primaryAccountId: String = "default"
    private var slots: [String: AccountSlot] = [:]
    private var slotOrder: [String] = []

    /// Set to fail every call with this error (tests of the error paths).
    var failure: APIClientError?

    init(scenario: Scenario = .loggedIn, has2FA: Bool = true) {
        self.scenario = scenario
        self.has2FA = has2FA
        let initialAuth: AuthState
        var initialPhone: String?
        switch scenario {
        case .unreachable, .loggedOut: initialAuth = .waitPhoneNumber
        case .telegramDisabled: initialAuth = .unknown
        case .waitingForQR: initialAuth = .waitQRConfirmation
        case .waitingForCode: initialAuth = .waitCode; initialPhone = "+1 555 ••• 4567"
        case .waitingForPassword: initialAuth = .waitPassword
        case .loggedIn, .loggedInEmpty, .loggedInQuiet, .reconnecting: initialAuth = .ready
        }
        var chats = Fixtures.chats
        var folders = Fixtures.folders
        var monitored: MonitoredChats
        let requests: [AccessRequest]
        var grantsStore: [Grant]
        switch scenario {
        case .loggedIn, .reconnecting:
            monitored = MonitoredChats(chatIds: ["-1001111111111"], folderIds: ["3"], effectiveChatIds: [])
            requests = Fixtures.requests
            grantsStore = Fixtures.grants
        case .loggedInQuiet:
            monitored = MonitoredChats(chatIds: ["-1001111111111"], folderIds: ["3"], effectiveChatIds: [])
            requests = []
            grantsStore = Fixtures.quietGrants
        default:
            monitored = MonitoredChats(chatIds: [], folderIds: [], effectiveChatIds: [])
            requests = []
            grantsStore = []
        }
        (monitored, chats, folders, grantsStore) = Self.recompute(monitored: monitored, chats: chats, folders: folders, grants: grantsStore)
        let primarySlot = AccountSlot(
            id: "default", label: nil, createdAt: startedAt, authState: initialAuth, phoneHint: initialPhone,
            chats: chats, folders: folders, monitored: monitored, requests: requests, grantsStore: grantsStore,
            headSeq: 4812,
            accountInfo: Account(userId: "123456789", displayName: "Ada Lovelace", username: "ada", phoneLast4: "4567")
        )
        slots["default"] = primarySlot
        slotOrder = ["default"]
    }

    private func resolveSlotId(_ accountId: String?) throws -> String {
        let id = accountId ?? primaryAccountId
        guard slots[id] != nil else {
            throw APIClientError.api(APIError(code: "account_not_found", message: "No account \(id).", details: ["account_id": .string(id)]), status: 404, passwordHint: nil)
        }
        return id
    }

    private func tdlib(for slot: AccountSlot) -> TDLibState {
        let connected: Bool = if case .reconnecting = scenario { false } else { slot.authState == .ready }
        return TDLibState(authState: slot.authState, connectionState: connected ? .ready : .connecting)
    }

    private func summary(for slot: AccountSlot) -> AccountSummary {
        let state = tdlib(for: slot)
        let info = slot.authState == .ready ? slot.accountInfo : nil
        return AccountSummary(
            id: slot.id, label: slot.label, isPrimary: slot.id == primaryAccountId,
            state: slot.authState, tdlib: state, account: info,
            chats: slot.monitored.effectiveChatIds.count, chatsRead: slot.monitored.effectiveChatIds.count,
            canSend: slot.authState == .ready && state.connectionState == .ready,
            monitoredChatCount: slot.monitored.effectiveChatIds.count,
            grantCount: slot.grantsStore.filter { $0.revokedAt == nil }.count,
            headSeq: slot.headSeq, createdAt: slot.createdAt
        )
    }

    // MARK: Test hooks

    func setFailure(_ error: APIClientError?) { failure = error }

    func setReloadMode(_ mode: ReloadMode) { reloadMode = mode }

    /// Simulates the gateway process being restarted: it reads its configuration again, so a
    /// Telegram session that was off comes up.
    func simulateRestarted() {
        for id in slotOrder {
            if slots[id]?.authState == .unknown { slots[id]?.authState = .waitPhoneNumber }
        }
    }

    /// Simulates the QR code being scanned on the phone.
    func simulateQRScanned(accountId: String? = nil) {
        let id = accountId ?? primaryAccountId
        guard slots[id]?.authState == .waitQRConfirmation else { return }
        slots[id]?.authState = has2FA ? .waitPassword : .ready
    }

    func addPendingRequest(_ request: AccessRequest, accountId: String? = nil) {
        let id = accountId ?? primaryAccountId
        slots[id]?.requests.append(request)
    }

    // MARK: Health and status

    func health() async throws -> Health {
        try gate()
        let primary = slots[primaryAccountId]
        let state = primary.map(tdlib(for:)) ?? TDLibState(authState: .unknown, connectionState: .waitingForNetwork)
        let readyCount = slotOrder.compactMap { slots[$0] }.filter { $0.authState == .ready }.count
        return Health(
            status: state.authState == .ready ? "ok" : "degraded",
            version: "0.1.0-fake", startedAt: startedAt, time: Date(),
            tdlib: state, headSeq: primary?.headSeq ?? 0,
            accountsCount: slotOrder.count, readyAccountsCount: readyCount
        )
    }

    func adminStatus(accountId: String?) async throws -> AdminStatus {
        try gate()
        let id = try resolveSlotId(accountId)
        let slot = slots[id]!
        let account = slot.authState == .ready ? slot.accountInfo : nil
        let activeGrants = slot.grantsStore.filter { $0.revokedAt == nil }
        let paused = activeGrants.filter { $0.webhook?.state == .paused }.count
        let active = activeGrants.filter { $0.webhook?.state == .active }.count
        let retrying = activeGrants.filter { $0.webhook?.state == .retrying }.count
        let allSummaries = accountId == nil ? slotOrder.compactMap { slots[$0] }.map(summary(for:)) : nil
        return AdminStatus(
            status: slot.authState == .ready ? "ok" : "degraded", version: "0.1.0-fake", startedAt: startedAt, time: Date(),
            tdlib: tdlib(for: slot), headSeq: slot.headSeq, account: account,
            monitoredChatCount: slot.monitored.effectiveChatIds.count, grantCount: activeGrants.count,
            webhooks: WebhookCounts(active: active, retrying: retrying, paused: paused),
            eventsLastHour: 37, oldestSeq: 1, mediaCacheBytes: 128 * 1024 * 1024,
            backfill: BackfillStatus(inProgress: false, chatsPending: 0),
            primaryAccountId: accountId == nil ? primaryAccountId : nil,
            accounts: allSummaries
        )
    }

    func reload() async throws -> ReloadResult {
        try gate()
        reloadCalls += 1
        switch reloadMode {
        case .missing:
            throw APIClientError.api(APIError(code: "not_found", message: "Unknown route.", details: [:]), status: 404, passwordHint: nil)
        case .disabled:
            return ReloadResult(telegram: .disabled)
        case .busyOnce:
            reloadMode = .works
            throw APIClientError.api(APIError(code: "reload_in_progress", message: "A reload is already running.", details: [:]), status: 409, passwordHint: nil)
        case .internalError:
            throw APIClientError.api(APIError(code: "internal", message: "TDLib did not close.", details: [:]), status: 500, passwordHint: nil)
        case .stuck:
            return ReloadResult(telegram: .started)
        case .works:
            var startedAny = false
            for id in slotOrder where slots[id]?.authState == .unknown {
                slots[id]?.authState = .waitPhoneNumber
                startedAny = true
            }
            return ReloadResult(telegram: startedAny ? .started : .unchanged)
        }
    }

    // MARK: Accounts

    func listAccounts() async throws -> AccountList {
        try gate()
        return AccountList(primaryAccountId: primaryAccountId, accounts: slotOrder.compactMap { slots[$0] }.map(summary(for:)))
    }

    func createAccount(label: String?) async throws -> AccountEnvelope {
        try gate()
        let hex = String(format: "%012x", nextAccount)
        nextAccount += 1
        let id = "acc_\(hex)"
        let slot = AccountSlot(
            id: id, label: label, createdAt: Date(), authState: .waitPhoneNumber, phoneHint: nil,
            chats: Fixtures.chats, folders: Fixtures.folders,
            monitored: MonitoredChats(chatIds: [], folderIds: [], effectiveChatIds: []),
            requests: [], grantsStore: [], headSeq: 0,
            accountInfo: Account(userId: "\(900_000_000 + nextAccount)", displayName: label ?? "Account \(nextAccount)", username: "user\(nextAccount)", phoneLast4: "9999")
        )
        slots[id] = slot
        slotOrder.append(id)
        return AccountEnvelope(account: summary(for: slot), status: try await adminStatus(accountId: id), primaryAccountId: primaryAccountId)
    }

    func updateAccount(id: String, label: String?, primary: Bool?) async throws -> AccountEnvelope {
        try gate()
        let resolved = try resolveSlotId(id)
        if let label { slots[resolved]?.label = label }
        if primary == true { primaryAccountId = resolved }
        return AccountEnvelope(account: summary(for: slots[resolved]!), status: nil, primaryAccountId: primaryAccountId)
    }

    func deleteAccount(id: String, force: Bool) async throws {
        try gate()
        let resolved = try resolveSlotId(id)
        slots.removeValue(forKey: resolved)
        slotOrder.removeAll { $0 == resolved }
        if primaryAccountId == resolved {
            primaryAccountId = slotOrder.first ?? ""
        }
    }

    // MARK: Login

    func auth(accountId: String?) async throws -> AuthInfo {
        try gate()
        let id = try resolveSlotId(accountId)
        slots[id]!.authReads += 1
        // A real link changes every ~30s; here every 8 reads (16s at the 2s poll).
        if slots[id]!.authState == .waitQRConfirmation, slots[id]!.authReads % 8 == 0 {
            slots[id]!.qrCounter += 1
        }
        return authInfo(for: slots[id]!)
    }

    private func authInfo(for slot: AccountSlot) -> AuthInfo {
        switch slot.authState {
        case .waitQRConfirmation:
            AuthInfo(authState: slot.authState, qrLink: "tg://login?token=" + Fixtures.qrTokens[slot.qrCounter % Fixtures.qrTokens.count])
        case .waitCode:
            AuthInfo(authState: slot.authState, phoneHint: slot.phoneHint, codeType: "telegram_message")
        case .waitPassword:
            AuthInfo(authState: slot.authState, passwordHint: "pet")
        default:
            AuthInfo(authState: slot.authState)
        }
    }

    func requestQRLogin(accountId: String?) async throws -> AuthInfo {
        try gate()
        let id = try resolveSlotId(accountId)
        try requireTelegram(slots[id]!)
        slots[id]!.qrCounter += 1
        slots[id]!.authState = .waitQRConfirmation
        return authInfo(for: slots[id]!)
    }

    func submitPhoneNumber(_ phoneNumber: String, accountId: String?) async throws -> AuthInfo {
        try gate()
        let id = try resolveSlotId(accountId)
        try requireTelegram(slots[id]!)
        guard phoneNumber.hasPrefix("+"), phoneNumber.count >= 8 else {
            throw invalid("phone_number", "Phone number must be in international format, e.g. +15551234567.")
        }
        slots[id]!.phoneHint = phoneNumber
        slots[id]!.authState = .waitCode
        return authInfo(for: slots[id]!)
    }

    func submitCode(_ code: String, accountId: String?) async throws -> AuthInfo {
        try gate()
        let id = try resolveSlotId(accountId)
        guard code == "12345" else { throw invalid("code", "The code is wrong. Try 12345 in the fake gateway.") }
        slots[id]!.authState = has2FA ? .waitPassword : .ready
        return authInfo(for: slots[id]!)
    }

    func submitPassword(_ password: String, accountId: String?) async throws -> AuthInfo {
        try gate()
        let id = try resolveSlotId(accountId)
        guard password == "hunter2" else {
            throw APIClientError.api(APIError(code: "invalid_request", message: "The password is wrong.", details: ["field": .string("password"), "reason": .string("wrong_password")]), status: 400, passwordHint: "pet")
        }
        slots[id]!.authState = .ready
        return authInfo(for: slots[id]!)
    }

    func submitEmailAddress(_ email: String, accountId: String?) async throws -> AuthInfo {
        try gate()
        let id = try resolveSlotId(accountId)
        slots[id]!.authState = .waitEmailCode
        return authInfo(for: slots[id]!)
    }

    func submitEmailCode(_ code: String, accountId: String?) async throws -> AuthInfo {
        try gate()
        let id = try resolveSlotId(accountId)
        slots[id]!.authState = has2FA ? .waitPassword : .ready
        return authInfo(for: slots[id]!)
    }

    func logout(accountId: String?) async throws {
        try gate()
        let id = try resolveSlotId(accountId)
        slots[id]!.authState = .waitPhoneNumber
    }

    // MARK: Chats

    func allChats(accountId: String?) async throws -> [Chat] {
        try gate()
        let id = try resolveSlotId(accountId)
        try requireLogin(slots[id]!)
        return slots[id]!.chats
    }

    func folders(accountId: String?) async throws -> [Folder] {
        try gate()
        let id = try resolveSlotId(accountId)
        try requireLogin(slots[id]!)
        return slots[id]!.folders
    }

    func monitoredChats(accountId: String?) async throws -> MonitoredChats {
        try gate()
        let id = try resolveSlotId(accountId)
        return slots[id]!.monitored
    }

    func setMonitoredChats(chatIds: [String], folderIds: [String], accountId: String?) async throws -> MonitoredChats {
        try gate()
        let id = try resolveSlotId(accountId)
        for chatId in chatIds where !slots[id]!.chats.contains(where: { $0.id == chatId }) {
            throw APIClientError.api(APIError(code: "chat_not_monitorable", message: "Unknown chat \(chatId).", details: ["chat_id": .string(chatId)]), status: 400, passwordHint: nil)
        }
        slots[id]!.monitored = MonitoredChats(chatIds: chatIds, folderIds: folderIds, effectiveChatIds: [])
        recomputeMonitored(for: id)
        return slots[id]!.monitored
    }

    private func recomputeMonitored(for id: String) {
        guard var slot = slots[id] else { return }
        (slot.monitored, slot.chats, slot.folders, slot.grantsStore) = Self.recompute(
            monitored: slot.monitored, chats: slot.chats, folders: slot.folders, grants: slot.grantsStore
        )
        slots[id] = slot
    }

    /// Derives `effective_chat_ids`, `is_monitored` flags and every grant's effective set
    /// from the monitored set, the way the daemon does.
    private static func recompute(monitored: MonitoredChats, chats: [Chat], folders: [Folder], grants: [Grant]) -> (MonitoredChats, [Chat], [Folder], [Grant]) {
        var effective = Set(monitored.chatIds)
        for folder in folders where monitored.folderIds.contains(folder.id) {
            effective.formUnion(folder.chatIds)
        }
        var monitored = monitored
        monitored.effectiveChatIds = chats.map(\.id).filter { effective.contains($0) }
        let chats = chats.map { var chat = $0; chat.isMonitored = effective.contains(chat.id); return chat }
        let folders = folders.map { var folder = $0; folder.isMonitored = monitored.folderIds.contains(folder.id); return folder }
        let grants = grants.map { var grant = $0; grant.effectiveChatIds = effectiveIds(for: grant.chats, monitored: monitored, folders: folders); return grant }
        return (monitored, chats, folders, grants)
    }

    private static func effectiveIds(for chats: GrantChats, monitored: MonitoredChats, folders: [Folder]) -> [String] {
        let granted: Set<String>
        if chats.isFolder, let folder = folders.first(where: { $0.id == chats.folderId }) {
            granted = Set(folder.chatIds)
        } else {
            granted = Set(chats.chatIds ?? [])
        }
        return monitored.effectiveChatIds.filter { granted.contains($0) }
    }

    // MARK: Access requests and grants

    func accessRequests(accountId: String?) async throws -> [AccessRequest] {
        try gate()
        let id = try resolveSlotId(accountId)
        return slots[id]!.requests.filter { $0.status == .pending }
    }

    func approve(requestId: String, selection: GrantChatSelection, scopes: [String]?, accountId: String?) async throws -> Grant {
        try gate()
        let id = try resolveSlotId(accountId)
        guard let index = slots[id]!.requests.firstIndex(where: { $0.requestId == requestId }) else {
            throw APIClientError.api(APIError(code: "not_found", message: "No such request.", details: [:]), status: 404, passwordHint: nil)
        }
        let request = slots[id]!.requests[index]
        guard request.status == .pending else {
            throw APIClientError.api(APIError(code: "already_resolved", message: "Already \(request.status.rawValue).", details: ["status": .string(request.status.rawValue)]), status: 409, passwordHint: nil)
        }
        let grantedScopes = scopes ?? request.scopes
        for scope in grantedScopes where !request.scopes.contains(scope) {
            throw APIClientError.api(APIError(code: "scope_not_requested", message: "\(scope) was not requested.", details: ["scope": .string(scope)]), status: 400, passwordHint: nil)
        }
        let grantChats: GrantChats
        switch selection {
        case .chats(let ids):
            for cid in ids where !slots[id]!.monitored.effectiveChatIds.contains(cid) {
                throw APIClientError.api(APIError(code: "chat_not_monitored", message: "Chat \(cid) is not monitored.", details: ["chat_id": .string(cid)]), status: 400, passwordHint: nil)
            }
            grantChats = GrantChats(mode: "list", chatIds: ids, folderId: nil, folderTitle: nil)
        case .folder(let folderId):
            guard let folder = slots[id]!.folders.first(where: { $0.id == folderId }), folder.isMonitored else {
                throw APIClientError.api(APIError(code: "folder_not_monitored", message: "Folder \(folderId) is not monitored.", details: ["folder_id": .string(folderId)]), status: 400, passwordHint: nil)
            }
            grantChats = GrantChats(mode: "folder", chatIds: nil, folderId: folder.id, folderTitle: folder.title)
        }
        let webhook = request.webhookUrl.map {
            WebhookStatus(url: $0, state: .active, cursorSeq: slots[id]!.headSeq, pendingEvents: 0, lastDeliveryAt: nil, lastError: nil, pausedAt: nil)
        }
        let grant = Grant(
            id: "grant_fake\(nextGrant)", app: AppInfo(name: request.name, description: request.description),
            scopes: grantedScopes, chats: grantChats,
            effectiveChatIds: Self.effectiveIds(for: grantChats, monitored: slots[id]!.monitored, folders: slots[id]!.folders),
            webhook: webhook, createdAt: Date(), lastSeenAt: nil, revokedAt: nil)
        nextGrant += 1
        slots[id]!.grantsStore.append(grant)
        slots[id]!.requests[index].status = .approved
        return grant
    }

    func deny(requestId: String, reason: String?, accountId: String?) async throws {
        try gate()
        let id = try resolveSlotId(accountId)
        guard let index = slots[id]!.requests.firstIndex(where: { $0.requestId == requestId }) else { return }
        slots[id]!.requests[index].status = .denied
    }

    func grants(accountId: String?) async throws -> [Grant] {
        try gate()
        let id = try resolveSlotId(accountId)
        return slots[id]!.grantsStore.filter { $0.revokedAt == nil }
    }

    func grantDetail(id grantId: String, accountId: String?) async throws -> GrantDetail {
        try gate()
        let id = try resolveSlotId(accountId)
        guard let grant = slots[id]!.grantsStore.first(where: { $0.id == grantId }) else {
            throw APIClientError.api(APIError(code: "not_found", message: "No such grant.", details: [:]), status: 404, passwordHint: nil)
        }
        return GrantDetail(grant: grant, stats: GrantStats(eventsDelivered24h: 812, websocketConnections: 1))
    }

    func revoke(grantId: String, accountId: String?) async throws {
        try gate()
        let id = try resolveSlotId(accountId)
        guard let index = slots[id]!.grantsStore.firstIndex(where: { $0.id == grantId }) else { return }
        slots[id]!.grantsStore[index].revokedAt = Date()
    }

    func resumeWebhook(grantId: String, accountId: String?) async throws {
        try gate()
        let id = try resolveSlotId(accountId)
        guard let index = slots[id]!.grantsStore.firstIndex(where: { $0.id == grantId }), var webhook = slots[id]!.grantsStore[index].webhook else {
            throw APIClientError.api(APIError(code: "webhook_not_configured", message: "No webhook.", details: [:]), status: 409, passwordHint: nil)
        }
        guard webhook.state == .paused else {
            throw APIClientError.api(APIError(code: "webhook_not_paused", message: "Webhook is \(webhook.state.rawValue).", details: ["state": .string(webhook.state.rawValue)]), status: 409, passwordHint: nil)
        }
        webhook.state = .active
        webhook.pausedAt = nil
        webhook.lastError = nil
        slots[id]!.grantsStore[index].webhook = webhook
    }

    func deliveries(grantId: String, limit: Int, accountId: String?) async throws -> [Delivery] {
        try gate()
        _ = try resolveSlotId(accountId)
        return Array(Fixtures.deliveries.prefix(limit))
    }

    // MARK: Helpers

    private func gate() throws {
        if let failure { throw failure }
        if case .unreachable = scenario { throw APIClientError.unreachable("Could not connect to the server.") }
    }

    /// Login calls need a Telegram session; a gateway without a key answers 503.
    private func requireTelegram(_ slot: AccountSlot) throws {
        guard slot.authState.isTelegramRunning else {
            throw APIClientError.api(APIError(code: "not_logged_in", message: "The gateway has no Telegram session.", details: ["auth_state": .string(slot.authState.rawValue)]), status: 503, passwordHint: nil)
        }
    }

    private func requireLogin(_ slot: AccountSlot) throws {
        guard slot.authState == .ready else {
            throw APIClientError.api(APIError(code: "not_logged_in", message: "The gateway has no Telegram session yet.", details: ["auth_state": .string(slot.authState.rawValue)]), status: 503, passwordHint: nil)
        }
    }

    private func invalid(_ field: String, _ message: String) -> APIClientError {
        .api(APIError(code: "invalid_request", message: message, details: ["field": .string(field)]), status: 400, passwordHint: nil)
    }
}

/// Sample data shaped like the examples in docs/api.md.
enum Fixtures {
    static let qrTokens = [
        "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA",
        "IB8eHRwbGhkYFxYVFBMSERAPDg0MCwoJCAcGBQQDAgE",
        "Zm9vYmFyYmF6cXV4MTIzNDU2Nzg5MGFiY2RlZmdoaWo",
    ]

    static let chats: [Chat] = [
        Chat(id: "-1001234567890", type: .channel, title: "Acme Product Updates", username: "acmeupdates", memberCount: 12840, isMonitored: false, photo: nil),
        Chat(id: "-1001987654321", type: .supergroup, title: "Acme Support", username: "acmesupport", memberCount: 3120, isMonitored: false, photo: nil),
        Chat(id: "-1001111111111", type: .channel, title: "Industry News", username: "industrynews", memberCount: 98000, isMonitored: false, photo: nil),
        Chat(id: "-1002222222222", type: .supergroup, title: "Swift Forums Digest", username: nil, memberCount: 540, isMonitored: false, photo: nil),
        Chat(id: "-987654321", type: .basicGroup, title: "Family", username: nil, memberCount: 6, isMonitored: false, photo: nil),
        Chat(id: "123456789", type: .private, title: "Alice", username: "alice", memberCount: nil, isMonitored: false, photo: nil),
        Chat(id: "-1003333333333", type: .channel, title: "Open Source Weekly", username: "opensourceweekly", memberCount: 2210, isMonitored: false, photo: nil),
    ]

    static let folders: [Folder] = [
        Folder(id: "3", title: "Product", chatIds: ["-1001234567890", "-1001987654321"], isMonitored: false),
        Folder(id: "5", title: "News", chatIds: ["-1001111111111", "-1003333333333"], isMonitored: false),
    ]

    static var groupRequest: AccessRequest {
        var request = requests[0]
        request.name = "Group Calendar"
        request.description = "Manage a shared group for event planning."
        request.scopes = ["groups:manage", "groups:leave"]
        request.requestedChats = .list(["-1001987654321"])
        request.requestedChatsStatus = request.requestedChatsStatus?.filter { $0.chatId == "-1001987654321" }
        request.webhookUrl = nil
        return request
    }

    static let requests: [AccessRequest] = [
        AccessRequest(
            requestId: "req_7Hs2kQm9vL4pX1nB8cR3tY6wZ0aD5eF2gJ4iK7lM9oP", status: .pending,
            name: "Community Analytics", description: "Classifies messages in product channels and counts topics per day.",
            scopes: ["messages:read", "history:read", "chats:read"],
            requestedChats: .list(["-1001234567890", "-1001987654321", "-1003333333333"]),
            requestedChatsStatus: [
                RequestedChatStatus(chatId: "-1001234567890", title: "Acme Product Updates", isMonitored: true),
                RequestedChatStatus(chatId: "-1001987654321", title: "Acme Support", isMonitored: true),
                RequestedChatStatus(chatId: "-1003333333333", title: "Open Source Weekly", isMonitored: false),
            ],
            webhookUrl: "https://analytics.example.com/tgw/events",
            createdAt: Date().addingTimeInterval(-120), expiresAt: Date().addingTimeInterval(13 * 60)),
    ]

    static let grants: [Grant] = [
        Grant(
            id: "grant_Ab3dE5fG7hJ9kL1m", app: AppInfo(name: "Support Triage", description: "Flags support questions and routes them."),
            scopes: ["messages:read", "chats:read"],
            chats: GrantChats(mode: "folder", chatIds: nil, folderId: "3", folderTitle: "Product"),
            effectiveChatIds: ["-1001234567890", "-1001987654321"],
            webhook: WebhookStatus(url: "https://triage.example.com/tgw", state: .active, cursorSeq: 4812, pendingEvents: 0, lastDeliveryAt: Date().addingTimeInterval(-90), lastError: nil, pausedAt: nil),
            createdAt: Date().addingTimeInterval(-86400 * 3), lastSeenAt: Date().addingTimeInterval(-30), revokedAt: nil),
        Grant(
            id: "grant_Xy9zW8vU7tS6rQ5p", app: AppInfo(name: "Archive", description: "Keeps a searchable copy of product channels."),
            scopes: ["messages:read", "history:read", "media:read", "chats:read"],
            chats: GrantChats(mode: "list", chatIds: ["-1001234567890"], folderId: nil, folderTitle: nil),
            effectiveChatIds: ["-1001234567890"],
            webhook: WebhookStatus(url: "https://archive.example.com/hooks/tgw", state: .paused, cursorSeq: 4610, pendingEvents: 202, lastDeliveryAt: Date().addingTimeInterval(-86400 * 2), lastError: "connection refused", pausedAt: Date().addingTimeInterval(-3600)),
            createdAt: Date().addingTimeInterval(-86400 * 10), lastSeenAt: Date().addingTimeInterval(-86400 * 2), revokedAt: nil),
    ]

    /// Two healthy apps: one delivering by webhook, one connected over WebSocket.
    static let quietGrants: [Grant] = [
        grants[0],
        Grant(
            id: "grant_Mn4oP5qR6sT7uV8w", app: AppInfo(name: "Mention Alerts", description: "Pings the team when the product is mentioned."),
            scopes: ["messages:read"],
            chats: GrantChats(mode: "list", chatIds: ["-1001111111111"], folderId: nil, folderTitle: nil),
            effectiveChatIds: ["-1001111111111"], webhook: nil,
            createdAt: Date().addingTimeInterval(-86400 * 6), lastSeenAt: Date().addingTimeInterval(-300), revokedAt: nil),
    ]

    static let deliveries: [Delivery] = [
        Delivery(deliveryId: "dlv_8Kp2mQ9xR4tV7wY1", firstSeq: 4810, lastSeq: 4812, eventCount: 2, attempt: 1, status: .succeeded, httpStatus: 200, error: nil, sentAt: Date().addingTimeInterval(-90), completedAt: Date().addingTimeInterval(-89)),
        Delivery(deliveryId: "dlv_1Aa2Bb3Cc4Dd5Ee6", firstSeq: 4600, lastSeq: 4609, eventCount: 10, attempt: 31, status: .failed, httpStatus: nil, error: "connection refused", sentAt: Date().addingTimeInterval(-3700), completedAt: Date().addingTimeInterval(-3690)),
    ]
}
