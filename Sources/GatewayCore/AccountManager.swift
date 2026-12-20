import Foundation
import Logging
import TDLibClient

/// Isolated runtime bundle for one Telegram account: its own `Store`, `EventLog`, `Grants`,
/// `AccessRequests`, `Monitor`, `Translator`, `MediaCache`, `MessageSender`, `MessageReader`,
/// `WebhookDispatcher`, `TelegramControl` / `TelegramHost`, and per-account `ShutdownSignal`.
public struct AccountRuntime: Sendable {
    public let id: String
    public let paths: AccountPaths?
    public let store: Store
    public let eventLog: EventLog
    public let grants: Grants
    public let accessRequests: AccessRequests
    public let monitor: Monitor
    public let translator: Translator
    public let mediaCache: MediaCache
    public let sender: MessageSender
    public let deletion: DeletionService
    public let reader: MessageReader
    public let dispatcher: WebhookDispatcher?
    public let telegram: any TelegramControl
    public let host: TelegramHost?
    public let shutdownSignal: ShutdownSignal

    public init(
        id: String,
        paths: AccountPaths? = nil,
        store: Store,
        eventLog: EventLog,
        grants: Grants,
        accessRequests: AccessRequests,
        monitor: Monitor,
        translator: Translator,
        mediaCache: MediaCache,
        sender: MessageSender,
        reader: MessageReader,
        dispatcher: WebhookDispatcher?,
        telegram: any TelegramControl,
        host: TelegramHost? = nil,
        shutdownSignal: ShutdownSignal = ShutdownSignal()
    ) {
        self.id = id
        self.paths = paths
        self.store = store
        self.eventLog = eventLog
        self.grants = grants
        self.accessRequests = accessRequests
        self.monitor = monitor
        self.translator = translator
        self.mediaCache = mediaCache
        self.sender = sender
        self.deletion = DeletionService(account: id, sender: sender, monitor: monitor)
        self.reader = reader
        self.dispatcher = dispatcher
        self.telegram = telegram
        self.host = host
        self.shutdownSignal = shutdownSignal
    }

    /// A cached chat with its read state and position as TDLib reports them now.
    public func live(_ chat: ChatInfo) async -> ChatInfo {
        var chat = chat
        if let state = await translator.state(chat.id) { chat.state = state }
        if chat.type == .private, let user = await translator.chatUserLoadingIfNeeded(chat.id) { chat.user = user }
        return chat
    }
}

/// Optional three-state patch value (used for `PATCH /v1/accounts/:id` `label`).
public enum FieldPatch<T: Sendable>: Sendable {
    case unchanged
    case set(T)
}

/// Snapshot of one account's state for `GatewayLink` (`hello` and `auth_state` frames).
public struct LinkAccountSnapshot: Sendable, Equatable {
    public var accountId: String
    public var label: String?
    public var isPrimary: Bool
    public var authState: String
    public var account: AccountInfo?
    public var headSeq: Int64

    public init(accountId: String, label: String? = nil, isPrimary: Bool = false, authState: String, account: AccountInfo?, headSeq: Int64) {
        self.accountId = accountId
        self.label = label
        self.isPrimary = isPrimary
        self.authState = authState
        self.account = account
        self.headSeq = headSeq
    }
}

/// What `GatewayLink` needs from the account layer. Implemented by `AccountManager` and by a
/// single-account adapter so existing link tests continue to work unchanged.
public protocol LinkAccountsProviding: Sendable {
    func primaryAccountId() async -> String?
    func accountSnapshots() async -> [LinkAccountSnapshot]
    func eventLog(for accountId: String?) async -> (accountId: String, eventLog: EventLog)?
}

/// Coordinates all isolated `AccountRuntime` instances for one gateway daemon, owns `accounts.json`,
/// passes `other_user_ids` on QR login, enforces duplicate `telegram_user_id` protection, fans out
/// `ConfigReloader` credential reloads, and shuts down all accounts concurrently.
public actor AccountManager: TelegramReloading, LinkAccountsProviding {
    public static let maxPendingAccounts = 5

    public typealias SessionFactory = @Sendable (
        _ accountId: String,
        _ paths: AccountPaths?,
        _ credentials: TelegramCredentials,
        _ otherUserIds: @escaping @Sendable () async -> [Int64]
    ) throws -> any ManagedTelegramSession

    private let paths: Paths?
    private let secrets: (any SecretStore)?
    private let config: Config
    private let adminToken: String?
    private let adminTokenHash: String?
    private let rateLimiter: RateLimiter
    private let clock: any GatewayClock
    private let webhookHTTP: (any WebhookHTTPClient)?
    private let sessionFactory: SessionFactory?
    private let logger: Logger

    private var registry: AccountRegistry
    private var runtimes: [String: AccountRuntime] = [:]
    private var monitorTasks: [String: Task<Void, Never>] = [:]
    private var authErrors: [String: APIError] = [:]
    private var credentials: TelegramCredentials?
    private var stopped = false

    /// Daemon and multi-account test initializer backed by `paths`, `secrets`, and `registry`.
    public init(
        paths: Paths?,
        secrets: (any SecretStore)?,
        config: Config,
        adminToken: String,
        rateLimiter: RateLimiter,
        clock: any GatewayClock = SystemClock(),
        webhookHTTP: (any WebhookHTTPClient)? = nil,
        registry: AccountRegistry,
        sessionFactory: SessionFactory? = nil,
        logger: Logger = Logger(label: "accounts")
    ) {
        self.paths = paths
        self.secrets = secrets
        self.config = config
        self.adminToken = adminToken
        self.adminTokenHash = Identifiers.hash(adminToken)
        self.rateLimiter = rateLimiter
        self.clock = clock
        self.webhookHTTP = webhookHTTP
        self.registry = registry
        self.sessionFactory = sessionFactory
        self.logger = logger
        self.credentials = TelegramCredentials(config: config)
    }

    /// Single-account adapter used by legacy single-account `Dependencies(...)` callers in tests.
    public init(
        single runtime: AccountRuntime,
        adminToken: String? = nil,
        rateLimiter: RateLimiter,
        config: Config,
        clock: any GatewayClock = SystemClock(),
        logger: Logger = Logger(label: "accounts")
    ) {
        self.paths = nil
        self.secrets = nil
        self.config = config
        self.adminToken = adminToken
        self.adminTokenHash = adminToken.map(Identifiers.hash)
        self.rateLimiter = rateLimiter
        self.clock = clock
        self.webhookHTTP = nil
        self.sessionFactory = nil
        self.logger = logger
        self.registry = AccountRegistry(
            primaryAccountId: runtime.id,
            accounts: [AccountRecord(id: runtime.id, label: nil, createdAt: clock.now)]
        )
        self.runtimes = [runtime.id: runtime]
    }

    /// Opens stores, loads monitors, starts webhook dispatchers, starts update pumps, and applies
    /// initial Telegram credentials for every account in `accounts.json`.
    public func start() async throws {
        for record in registry.accounts {
            if runtimes[record.id] == nil {
                try await openRuntime(for: record.id)
            }
        }
        if let credentials {
            _ = try await applyCredentials(credentials)
        }
    }

    /// Default session factory using real `TelegramSession` and per-account `SecretStore` DB key.
    public static func defaultSessionFactory(
        secrets: any SecretStore,
        version: String,
        logger: Logger = Logger(label: "telegram")
    ) -> SessionFactory {
        { accountId, accountPaths, credentials, otherUserIds in
            guard let accountPaths else {
                throw GatewayError.invalid("account \(accountId) has no storage paths")
            }
            try accountPaths.prepare()
            let key = try Secrets.databaseKey(secrets, accountId: accountId)
            let parameters = TDLibParameters(
                apiId: credentials.apiId,
                apiHash: credentials.apiHash,
                databaseDirectory: accountPaths.tdlib.path,
                filesDirectory: accountPaths.tdlibFiles.path,
                databaseEncryptionKey: key,
                applicationVersion: version
            )
            var accountLogger = logger
            accountLogger[metadataKey: "account"] = .string(accountId)
            return TelegramSession(parameters: parameters, logger: accountLogger, otherUserIds: otherUserIds)
        }
    }

    // MARK: Lookups

    public func listRecords() -> (primaryAccountId: String?, records: [AccountRecord]) {
        (registry.primaryAccountId, registry.accounts)
    }

    public func record(for accountId: String) -> AccountRecord? {
        registry.accounts.first { $0.id == accountId }
    }

    public func allRuntimes() -> [AccountRuntime] {
        registry.accounts.compactMap { runtimes[$0.id] }
    }

    public func runtime(for accountId: String) -> AccountRuntime? {
        runtimes[accountId]
    }

    public func primaryAccountId() -> String? {
        if let primary = registry.primaryAccountId, runtimes[primary] != nil { return primary }
        return registry.accounts.first.flatMap { runtimes[$0.id] != nil ? $0.id : nil }
    }

    public func primaryRuntime() -> AccountRuntime? {
        primaryAccountId().flatMap { runtimes[$0] }
    }

    /// Returns the primary account runtime, lazily creating `"default"` if zero accounts exist
    /// (preserves 100% backwards compatibility for legacy `/v1/*` and `/v1/admin/*` callers).
    public func primaryOrCreateDefault() async throws -> AccountRuntime {
        if let primary = primaryRuntime() { return primary }
        let (_, runtime) = try await createAccount(id: Identifiers.defaultAccountId, label: nil, setPrimary: true)
        return runtime
    }

    public func authError(for accountId: String) -> APIError? {
        authErrors[accountId]
    }

    public func clearAuthError(for accountId: String) {
        authErrors.removeValue(forKey: accountId)
    }

    public func otherUserIds(excluding accountId: String) async -> [Int64] {
        var ids: [Int64] = []
        for record in registry.accounts where record.id != accountId {
            if let rt = runtimes[record.id], let live = await rt.telegram.account(), live.userId != 0 {
                ids.append(live.userId)
            } else if let cached = record.telegramUserId, cached != 0 {
                ids.append(cached)
            }
        }
        return ids
    }

    // MARK: Account Lifecycle

    /// Creates a new isolated account slot (`acc_<12 lowercase hex>` unless an explicit `id` is
    /// passed), opens its store, starts its TDLib client if credentials are configured, and
    /// persists `accounts.json`.
    @discardableResult
    public func createAccount(id explicitId: String? = nil, label: String? = nil, setPrimary: Bool = false) async throws -> (AccountRecord, AccountRuntime) {
        guard !stopped else { throw APIError.internalError("The gateway is shutting down.") }
        let cleanLabel = try validateLabel(label)

        // Cap unauthenticated pending slots so runaway callers cannot spawn unbounded TDLib clients.
        var pendingCount = 0
        for rt in allRuntimes() {
            if await rt.telegram.authState() != .ready { pendingCount += 1 }
        }
        if pendingCount >= Self.maxPendingAccounts {
            throw APIError.tooManyPendingAccounts
        }

        let id: String
        if let explicitId {
            guard Identifiers.isValidAccountId(explicitId) else {
                throw APIError.invalidRequest("account_id", "must match ^[a-z][a-z0-9_-]{0,63}$")
            }
            if let existing = runtimes[explicitId], let existingRecord = record(for: explicitId) {
                return (existingRecord, existing)
            }
            id = explicitId
        } else {
            var candidate = Identifiers.accountId()
            while runtimes[candidate] != nil || registry.accounts.contains(where: { $0.id == candidate }) {
                candidate = Identifiers.accountId()
            }
            id = candidate
        }

        let record = AccountRecord(id: id, label: cleanLabel, createdAt: clock.now)
        let runtime = try await openRuntime(for: id)
        registry.accounts.append(record)
        if setPrimary || registry.primaryAccountId == nil {
            registry.primaryAccountId = id
        }
        try persistRegistry()

        if let credentials, let host = runtime.host {
            _ = try await host.apply(credentials)
        }
        return (record, runtime)
    }

    /// Updates an account's label and/or promotes it to `primary_account_id`.
    @discardableResult
    public func updateAccount(_ accountId: String, label: FieldPatch<String?> = .unchanged, setPrimary: Bool = false) async throws -> AccountRecord {
        guard let index = registry.accounts.firstIndex(where: { $0.id == accountId }) else {
            throw APIError.accountNotFound(accountId)
        }
        if case .set(let newLabel) = label {
            registry.accounts[index].label = try validateLabel(newLabel)
        }
        if setPrimary {
            registry.primaryAccountId = accountId
        }
        try persistRegistry()
        return registry.accounts[index]
    }

    /// Permanently deletes an account slot: closes WebSockets (`1001`), stops webhooks and monitor,
    /// logs out (unless `force`), awaits TDLib `.closed`, deletes `accounts/<id>/` and its DB key,
    /// and promotes the next account to `primary_account_id` if needed.
    public func deleteAccount(_ accountId: String, force: Bool = false) async throws {
        guard let runtime = runtimes[accountId] else {
            throw APIError.accountNotFound(accountId)
        }

        await runtime.shutdownSignal.trigger()
        await runtime.dispatcher?.shutdown()
        monitorTasks.removeValue(forKey: accountId)?.cancel()

        if let host = runtime.host {
            let closed: Bool
            if force {
                await host.shutdown()
                closed = true
            } else {
                closed = await host.logOutAndShutdown()
            }
            if !closed && !force {
                throw APIError.internalError("TDLib did not confirm account \(accountId) closed; retry with ?force=true or restart the gateway.")
            }
        } else if !force, await runtime.telegram.isReady() {
            try? await runtime.telegram.logOut()
        }

        runtimes.removeValue(forKey: accountId)
        authErrors.removeValue(forKey: accountId)

        if let accountPaths = runtime.paths {
            try? FileManager.default.removeItem(at: accountPaths.home)
        }
        if let secrets {
            try? Secrets.deleteDatabaseKey(secrets, accountId: accountId)
        }

        registry.accounts.removeAll { $0.id == accountId }
        if registry.primaryAccountId == accountId {
            registry.primaryAccountId = await chooseNextPrimary()
        }
        try persistRegistry()
    }

    private func chooseNextPrimary() async -> String? {
        for record in registry.accounts {
            if let rt = runtimes[record.id], await rt.telegram.isReady() {
                return record.id
            }
        }
        return registry.accounts.first?.id
    }

    // MARK: Duplicate Account Guard & Metadata Sync

    /// Called after auth steps, auth status polls, and `updateAuthorizationState` updates.
    /// Enforces the duplicate `telegram_user_id` guard and persists `getMe` metadata into
    /// `accounts.json`.
    public func reconcileReadyAccount(_ accountId: String) async throws {
        guard let runtime = runtimes[accountId] else { return }
        let state = await runtime.telegram.authState()
        guard state == .ready, let info = await runtime.telegram.account(), info.userId != 0 else {
            return
        }

        // Check whether any OTHER account already owns this Telegram user_id.
        for record in registry.accounts where record.id != accountId {
            let existingUserId: Int64?
            if let otherRt = runtimes[record.id], let live = await otherRt.telegram.account(), live.userId != 0 {
                existingUserId = live.userId
            } else {
                existingUserId = record.telegramUserId
            }
            if existingUserId == info.userId {
                let error = APIError.duplicateAccount(existingAccountId: record.id, userId: info.userId)
                authErrors[accountId] = error
                logger.warning("duplicate Telegram user \(info.userId) logged into \(accountId); already owned by \(record.id); logging out duplicate slot")
                try? await runtime.telegram.logOut()
                clearAccountMetadata(accountId)
                throw error
            }
        }

        authErrors.removeValue(forKey: accountId)
        if let index = registry.accounts.firstIndex(where: { $0.id == accountId }) {
            let current = registry.accounts[index]
            if current.telegramUserId != info.userId
                || current.username != info.username
                || current.displayName != info.displayName
                || current.phoneHint != info.phoneLast4 {
                registry.accounts[index].telegramUserId = info.userId
                registry.accounts[index].username = info.username
                registry.accounts[index].displayName = info.displayName
                registry.accounts[index].phoneHint = info.phoneLast4
                try? persistRegistry()
            }
        }
    }

    public func clearAccountMetadata(_ accountId: String) {
        if let index = registry.accounts.firstIndex(where: { $0.id == accountId }) {
            registry.accounts[index].telegramUserId = nil
            registry.accounts[index].username = nil
            registry.accounts[index].displayName = nil
            registry.accounts[index].phoneHint = nil
            try? persistRegistry()
        }
    }

    // MARK: Authentication & Cross-Account Token Resolution

    /// Authenticates a bearer token globally (for `/v1/accounts` itself) and returns whether it is
    /// the admin token or an app grant belonging to one account.
    public func authenticateAny(bearer token: String?) async throws -> (principal: Principal, owningAccountId: String?) {
        guard let token, !token.isEmpty else { throw APIError.missingToken }
        guard Identifiers.looksLikeToken(token) else { throw APIError.invalidToken }
        let hash = Identifiers.hash(token)
        if let adminTokenHash, hash == adminTokenHash {
            return (.admin, nil)
        }
        if adminTokenHash == nil, let primary = primaryRuntime() {
            let principal = try await primary.grants.authenticate(bearer: token)
            return (principal, principal.isAdmin ? nil : primary.id)
        }
        for rt in allRuntimes() {
            if try await rt.grants.ownsGrant(tokenHash: hash) {
                let principal = try await rt.grants.authenticate(bearer: token)
                return (principal, rt.id)
            }
        }
        throw APIError.invalidToken
    }

    /// Authenticates a bearer token against either an explicit `:account_id` route or a legacy
    /// unscoped `/v1/*` route.
    ///
    /// - Explicit `accountId`: Admin sees `404 account_not_found` if unknown; app tokens get
    ///   `401 invalid_token` when the account does not exist or belongs to another account (never
    ///   leaking whether other accounts exist).
    /// - Legacy (`accountId == nil`): Admin targets `primary_account_id` (lazily creating `"default"`
    ///   when zero accounts exist); app tokens resolve to whichever account owns their grant.
    public func authenticate(bearer token: String?, accountId: String?) async throws -> (principal: Principal, runtime: AccountRuntime) {
        guard let token, !token.isEmpty else { throw APIError.missingToken }
        guard Identifiers.looksLikeToken(token) else { throw APIError.invalidToken }
        let hash = Identifiers.hash(token)
        let isAdmin: Bool
        if let adminTokenHash {
            isAdmin = (hash == adminTokenHash)
        } else if let primary = primaryRuntime() {
            let p = try? await primary.grants.authenticate(bearer: token)
            isAdmin = (p == .admin)
        } else {
            isAdmin = false
        }

        if let accountId {
            guard let runtime = runtimes[accountId] else {
                if isAdmin { throw APIError.accountNotFound(accountId) }
                throw APIError.invalidToken
            }
            if isAdmin { return (.admin, runtime) }
            let principal = try await runtime.grants.authenticate(bearer: token)
            return (principal, runtime)
        } else {
            if isAdmin {
                let runtime = try await primaryOrCreateDefault()
                return (.admin, runtime)
            }
            for rt in allRuntimes() {
                if try await rt.grants.ownsGrant(tokenHash: hash) {
                    let principal = try await rt.grants.authenticate(bearer: token)
                    return (principal, rt)
                }
            }
            throw APIError.invalidToken
        }
    }

    /// Searches all accounts' stores for a legacy `GET /v1/access-requests/:id` poll.
    public func findAccessRequest(_ requestId: String) async throws -> (runtime: AccountRuntime, request: AccessRequest)? {
        for rt in allRuntimes() {
            if let request = try await rt.accessRequests.get(requestId) {
                return (rt, request)
            }
        }
        return nil
    }

    // MARK: Credentials Reload & Maintenance

    public func applyCredentials(_ wanted: TelegramCredentials?) async throws -> (overall: TelegramReloadOutcome, perAccount: [String: TelegramReloadOutcome]) {
        credentials = wanted
        var perAccount: [String: TelegramReloadOutcome] = [:]
        for rt in allRuntimes() {
            guard let host = rt.host else { continue }
            perAccount[rt.id] = try await host.apply(wanted)
        }
        let overall: TelegramReloadOutcome
        if perAccount.isEmpty {
            overall = wanted == nil ? .disabled : .unchanged
        } else if perAccount.values.contains(.restarted) {
            overall = .restarted
        } else if perAccount.values.contains(.started) {
            overall = .started
        } else if perAccount.values.allSatisfy({ $0 == .disabled }) {
            overall = .disabled
        } else {
            overall = .unchanged
        }
        return (overall, perAccount)
    }

    public func applyReload(_ wanted: TelegramCredentials?) async throws -> (telegram: TelegramReloadOutcome, accounts: [String: TelegramReloadOutcome]?) {
        let (overall, perAccount) = try await applyCredentials(wanted)
        return (overall, perAccount)
    }

    public func sweepAndApplyRetention(days: Int?) async {
        for rt in allRuntimes() {
            await Maintenance.sweep(accessRequests: rt.accessRequests, grants: rt.grants, rateLimiter: rateLimiter)
            if let days {
                do {
                    let (deleted, oldest) = try await Maintenance.applyRetention(days: days, clock: clock, eventLog: rt.eventLog, grants: rt.grants)
                    if deleted > 0 {
                        logger.info("retention [\(rt.id)]: deleted \(deleted) events, oldest seq is now \(oldest)")
                    }
                } catch let error as APIError where error.code == "cursor_behind" {
                    logger.warning("retention [\(rt.id)] skipped: \(error.message)")
                } catch {
                    logger.error("retention [\(rt.id)] failed: \(error)")
                }
            }
        }
    }

    /// Shuts down all accounts concurrently so all TDLib binlogs flush in parallel within launchd's
    /// shutdown timeout.
    public func shutdown() async {
        stopped = true
        let tasks = monitorTasks
        monitorTasks.removeAll()
        for (_, task) in tasks { task.cancel() }

        let all = Array(runtimes.values)
        await withTaskGroup(of: Void.self) { group in
            for rt in all {
                group.addTask {
                    await rt.shutdownSignal.trigger()
                    await rt.dispatcher?.shutdown()
                    await rt.host?.shutdown()
                }
            }
        }
    }

    // MARK: Rendering Helpers

    public func accountSummaryJSON(for accountId: String) async throws -> JSONValue {
        guard let record = record(for: accountId), let rt = runtimes[accountId] else {
            throw APIError.accountNotFound(accountId)
        }
        try? await reconcileReadyAccount(accountId)
        let freshRecord = self.record(for: accountId) ?? record
        let authState = await rt.telegram.authStateName()
        let connection = await rt.telegram.connectionState()
        let liveAccount = await rt.telegram.account()
        let accountJSON: JSONValue
        if authState == "ready" {
            accountJSON = (liveAccount ?? freshRecord.cachedAccountInfo)?.json ?? .null
        } else {
            accountJSON = .null
        }
        let monitoredCount = try await rt.store.effectiveMonitoredChatIds().count
        let grantsCount = try await rt.grants.list(includeRevoked: false).count
        let headSeq = try await rt.eventLog.headSeq()
        let canSend = authState == "ready" && (connection == .ready || connection == .updating)
        let isPrimary = (primaryAccountId() == accountId)
        return [
            "id": .string(accountId),
            "label": .optional(freshRecord.label),
            "is_primary": .bool(isPrimary),
            "state": .string(authState),
            "tdlib": ["auth_state": .string(authState), "connection_state": .string(connection.rawValue)],
            "account": accountJSON,
            "chats": .number(Double(monitoredCount)),
            "chats_read": .number(Double(monitoredCount)),
            "can_send": .bool(canSend),
            "monitored_chat_count": .number(Double(monitoredCount)),
            "grant_count": .number(Double(grantsCount)),
            "head_seq": .number(Double(headSeq)),
            "created_at": .date(freshRecord.createdAt),
        ]
    }

    public func accountStatusJSON(
        for accountId: String,
        startedAt: Date,
        version: String,
        includeLinks: Bool,
        links: JSONValue?
    ) async throws -> JSONValue {
        guard let rt = runtimes[accountId] else {
            throw APIError.accountNotFound(accountId)
        }
        try? await reconcileReadyAccount(accountId)
        let authState = await rt.telegram.authStateName()
        let connection = await rt.telegram.connectionState()
        let grants = try await rt.grants.list(includeRevoked: false)
        var webhooks = ["active": 0, "retrying": 0, "paused": 0]
        for grant in grants {
            if let state = grant.webhook?.state.rawValue { webhooks[state, default: 0] += 1 }
        }
        let backfill = await rt.monitor.backfill
        let liveAccount = await rt.telegram.account()
        let accountJSON: JSONValue = (authState == "ready" ? (liveAccount ?? record(for: accountId)?.cachedAccountInfo)?.json : nil) ?? .null
        var body: JSONObjectValue = [
            "account_id": .string(accountId),
            "status": authState == "ready" && connection == .ready ? "ok" : "degraded",
            "version": .string(version),
            "started_at": .date(startedAt),
            "time": .date(clock.now),
            "tdlib": ["auth_state": .string(authState), "connection_state": .string(connection.rawValue)],
            "head_seq": .number(Double(try await rt.eventLog.headSeq())),
            "account": accountJSON,
            "monitored_chat_count": .number(Double(try await rt.store.effectiveMonitoredChatIds().count)),
            "grant_count": .number(Double(grants.count)),
            "webhooks": [
                "active": .number(Double(webhooks["active"] ?? 0)),
                "retrying": .number(Double(webhooks["retrying"] ?? 0)),
                "paused": .number(Double(webhooks["paused"] ?? 0)),
            ],
            "events_last_hour": .number(Double(try await rt.store.eventCount(recordedAfter: clock.now.addingTimeInterval(-3600)))),
            "events_today": .number(Double(try await rt.store.eventCount(recordedAfter: Calendar.current.startOfDay(for: clock.now)))),
            "oldest_seq": .optional(try await rt.eventLog.oldestSeq()),
            "media_cache_bytes": .number(Double(try await rt.mediaCache.cachedBytes())),
            "backfill": ["in_progress": .bool(backfill.inProgress), "chats_pending": .number(Double(backfill.chatsPending))],
        ]
        if includeLinks, let links { body["links"] = links }
        return .object(body)
    }

    // MARK: LinkAccountsProviding

    public func accountSnapshots() async -> [LinkAccountSnapshot] {
        var result: [LinkAccountSnapshot] = []
        let primary = primaryAccountId()
        for record in registry.accounts {
            guard let rt = runtimes[record.id] else { continue }
            let state = await rt.telegram.authStateName()
            let account = state == "ready" ? await rt.telegram.account() : nil
            let headSeq = (try? await rt.eventLog.headSeq()) ?? 0
            result.append(LinkAccountSnapshot(
                accountId: record.id,
                label: record.label,
                isPrimary: record.id == primary,
                authState: state,
                account: account,
                headSeq: headSeq
            ))
        }
        return result
    }

    public func eventLog(for accountId: String?) async -> (accountId: String, eventLog: EventLog)? {
        if let accountId {
            guard let rt = runtimes[accountId] else { return nil }
            return (rt.id, rt.eventLog)
        }
        guard let rt = primaryRuntime() else { return nil }
        return (rt.id, rt.eventLog)
    }

    // MARK: Internals

    @discardableResult
    private func openRuntime(for accountId: String) async throws -> AccountRuntime {
        let accountPaths: AccountPaths?
        let store: Store
        if let paths {
            let ap = paths.account(accountId)
            try ap.prepare()
            accountPaths = ap
            store = try Store.open(databaseURL: ap.database)
            MessageSender.removeStaleUploads(in: ap.uploads, olderThan: clock.now.addingTimeInterval(-24 * 3600))
            MessageSender.removeStaleUploads(in: ap.outbox, olderThan: clock.now.addingTimeInterval(-24 * 3600))
        } else {
            accountPaths = nil
            store = try Store.inMemory()
        }

        let factory = sessionFactory
        let hostLogger: Logger = {
            var l = Logger(label: "telegram")
            l[metadataKey: "account"] = .string(accountId)
            return l
        }()
        let host = TelegramHost(logger: hostLogger) { [weak self] creds in
            guard let factory else {
                throw GatewayError.invalid("No session factory configured for account \(accountId)")
            }
            let others: @Sendable () async -> [Int64] = { [weak self] in
                guard let self else { return [] }
                return await self.otherUserIds(excluding: accountId)
            }
            return try factory(accountId, accountPaths, creds, others)
        }

        let translator = Translator(tdlib: host)
        let eventLog = EventLog(store: store, clock: clock)
        let grants = Grants(store: store, adminToken: adminToken ?? "", clock: clock, accountId: accountId, tdlib: host)
        let accessRequests = AccessRequests(store: store, grants: grants, clock: clock, accountId: accountId)
        var monitorLogger = Logger(label: "monitor")
        monitorLogger[metadataKey: "account"] = .string(accountId)
        let monitor = Monitor(store: store, eventLog: eventLog, translator: translator, tdlib: host, clock: clock, logger: monitorLogger)
        var mediaLogger = Logger(label: "media")
        mediaLogger[metadataKey: "account"] = .string(accountId)
        let mediaCache = MediaCache(store: store, tdlib: host, maxBytes: config.mediaCacheMaxBytes, clock: clock, logger: mediaLogger)
        let dispatcher: WebhookDispatcher? = webhookHTTP.map { http in
            var whLogger = Logger(label: "webhooks")
            whLogger[metadataKey: "account"] = .string(accountId)
            return WebhookDispatcher(store: store, eventLog: eventLog, grants: grants, http: http, clock: clock, logger: whLogger, accountId: accountId)
        }
        let extraOutboxes = paths.map { [$0.outbox] } ?? []
        let sender = MessageSender(
            grants: grants, translator: translator, telegram: host, rateLimiter: rateLimiter, clock: clock,
            uploadDirectory: accountPaths?.uploads, extraOutboxDirectories: extraOutboxes, accountId: accountId
        )
        let reader = MessageReader(grants: grants, translator: translator, telegram: host, rateLimiter: rateLimiter, accountId: accountId)
        let runtime = AccountRuntime(
            id: accountId, paths: accountPaths, store: store, eventLog: eventLog, grants: grants,
            accessRequests: accessRequests, monitor: monitor, translator: translator, mediaCache: mediaCache,
            sender: sender, reader: reader, dispatcher: dispatcher, telegram: host, host: host
        )

        try await monitor.load()
        await dispatcher?.start()

        let updates = host.updates
        monitorTasks[accountId] = Task { [weak self] in
            for await update in updates {
                if update.object.type == "updateAuthorizationState",
                   update.object.object("authorization_state")?.type == "authorizationStateReady" {
                    try? await self?.reconcileReadyAccount(accountId)
                }
                await monitor.handle(update: update)
                await sender.observe(update)
            }
        }

        runtimes[accountId] = runtime
        return runtime
    }

    private func validateLabel(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard trimmed.count <= 64 else {
            throw APIError.invalidRequest("label", "must be at most 64 characters")
        }
        return trimmed
    }

    private func persistRegistry() throws {
        guard let paths else { return }
        try registry.save(to: paths.accountsRegistry)
    }
}
