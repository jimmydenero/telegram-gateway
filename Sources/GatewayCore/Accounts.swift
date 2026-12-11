import Foundation
import Logging

/// One persisted Telegram account slot in `<TGW_HOME>/accounts.json`.
public struct AccountRecord: Sendable, Equatable {
    public var id: String
    public var label: String?
    public var createdAt: Date
    public var telegramUserId: Int64?
    public var username: String?
    public var displayName: String?
    /// Last 4 digits of the phone number (cached when signed in).
    public var phoneHint: String?

    public init(
        id: String, label: String? = nil, createdAt: Date,
        telegramUserId: Int64? = nil, username: String? = nil, displayName: String? = nil, phoneHint: String? = nil
    ) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
        self.telegramUserId = telegramUserId
        self.username = username
        self.displayName = displayName
        self.phoneHint = phoneHint
    }

    public var json: JSONValue {
        [
            "id": .string(id),
            "label": .optional(label),
            "created_at": .date(createdAt),
            "telegram_user_id": telegramUserId.map { .number(Double($0)) } ?? .null,
            "username": .optional(username),
            "display_name": .optional(displayName),
            "phone_hint": .optional(phoneHint),
        ]
    }

    public var cachedAccountInfo: AccountInfo? {
        guard let userId = telegramUserId else { return nil }
        return AccountInfo(
            userId: userId,
            displayName: displayName ?? "",
            username: username,
            phoneLast4: phoneHint
        )
    }

    public static func decode(_ value: JSONValue) throws -> AccountRecord {
        guard let object = value.objectValue else {
            throw GatewayError.invalid("accounts.json: account entry must be a JSON object")
        }
        guard let id = object["id"]?.stringValue, Identifiers.isValidAccountId(id) else {
            throw GatewayError.invalid("accounts.json: invalid account id")
        }
        let label = object["label"]?.stringValue
        let createdAt: Date
        if let raw = object["created_at"]?.stringValue, let parsed = Timestamp.parse(raw) {
            createdAt = parsed
        } else {
            createdAt = Date()
        }
        let userId: Int64?
        if let raw = object["telegram_user_id"] {
            if let intVal = raw.int64Value {
                userId = intVal
            } else if let strVal = raw.stringValue, let parsed = Int64(strVal) {
                userId = parsed
            } else {
                userId = nil
            }
        } else {
            userId = nil
        }
        let username = object["username"]?.stringValue
        let displayName = object["display_name"]?.stringValue
        let phoneHint = object["phone_hint"]?.stringValue ?? object["phone_last4"]?.stringValue
        return AccountRecord(
            id: id, label: label, createdAt: createdAt,
            telegramUserId: userId, username: username, displayName: displayName, phoneHint: phoneHint
        )
    }
}

/// The persisted `<TGW_HOME>/accounts.json` registry (schema v1).
public struct AccountRegistry: Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var primaryAccountId: String?
    public var accounts: [AccountRecord]

    public init(version: Int = AccountRegistry.currentVersion, primaryAccountId: String?, accounts: [AccountRecord]) {
        self.version = version
        self.primaryAccountId = primaryAccountId
        self.accounts = accounts
    }

    public var json: JSONValue {
        [
            "version": .number(Double(version)),
            "primary_account_id": .optional(primaryAccountId),
            "accounts": .array(accounts.map(\.json)),
        ]
    }

    public static func load(from url: URL) throws -> AccountRegistry {
        let data = try Data(contentsOf: url)
        let parsed = try JSONValue.parse(data)
        guard let object = parsed.objectValue else {
            throw GatewayError.invalid("\(url.path): expected a JSON object")
        }
        let version = object["version"]?.intValue ?? currentVersion
        let primary = object["primary_account_id"]?.stringValue
        let rawAccounts = object["accounts"]?.arrayValue ?? []
        let accounts = try rawAccounts.map(AccountRecord.decode)
        var resolvedPrimary = primary
        if let p = resolvedPrimary, !accounts.contains(where: { $0.id == p }) {
            resolvedPrimary = accounts.first?.id
        }
        if resolvedPrimary == nil {
            resolvedPrimary = accounts.first?.id
        }
        return AccountRegistry(version: version, primaryAccountId: resolvedPrimary, accounts: accounts)
    }

    /// Writes `accounts.json` atomically (`accounts.json.tmp` → `replaceItemAt`).
    public func save(to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data((json.pretty() + "\n").utf8)
        let temporary = url.appendingPathExtension("tmp")
        try data.write(to: temporary, options: [.atomic])
        _ = try fm.replaceItemAt(url, withItemAt: temporary)
    }
}

/// Automatic, crash-safe, zero-loss migration from the legacy single-account layout
/// (`<home>/tdlib/`, `<home>/gateway.sqlite`, `<home>/uploads/`, `"tdlib-db-key"`) into
/// `<home>/accounts/default/` and `<home>/accounts.json`.
///
/// Must run immediately after `InstanceLock.acquire` and before any `Store` or `TDLibClient`
/// is opened.
public enum AccountMigrator {
    @discardableResult
    public static func migrateIfNeeded(
        paths: Paths,
        secrets: any SecretStore,
        clock: any GatewayClock = SystemClock(),
        logger: Logger = Logger(label: "migration")
    ) async throws -> AccountRegistry {
        let fm = FileManager.default
        let hasRegistry = fm.fileExists(atPath: paths.accountsRegistry.path)
        let hasCheckpoint = fm.fileExists(atPath: paths.migrationState.path)

        if hasRegistry && !hasCheckpoint {
            return try AccountRegistry.load(from: paths.accountsRegistry)
        }

        let hasLegacyDB = fm.fileExists(atPath: paths.database.path)
        let hasLegacyTDLib = fm.fileExists(atPath: paths.tdlib.appending(path: "td.binlog").path)
            || fm.fileExists(atPath: paths.tdlib.appending(path: "db.sqlite").path)

        // Fresh install: no legacy data and no interrupted migration. Start with an empty
        // registry; legacy `/v1/admin/*` callers lazily create `"default"` on demand, while
        // `POST /v1/accounts` allocates `acc_<12 hex>` slots cleanly.
        if !hasLegacyDB && !hasLegacyTDLib && !hasCheckpoint {
            try fm.createDirectory(at: paths.accountsDir, withIntermediateDirectories: true)
            removeEmptyLegacyTDLib(at: paths.tdlib)
            let registry = AccountRegistry(primaryAccountId: nil, accounts: [])
            try registry.save(to: paths.accountsRegistry)
            return registry
        }

        // Legacy upgrade or crash recovery.
        let targetId: String
        if hasCheckpoint,
           let data = try? Data(contentsOf: paths.migrationState),
           let parsed = try? JSONValue.parse(data),
           let savedId = parsed["account_id"]?.stringValue,
           Identifiers.isValidAccountId(savedId) {
            targetId = savedId
            logger.info("resuming interrupted multi-account migration for account \(targetId)")
        } else {
            targetId = Identifiers.defaultAccountId
            try writeCheckpoint(accountId: targetId, to: paths.migrationState)
            logger.info("migrating legacy single-account home into accounts/\(targetId)/")
        }

        let accountPaths = paths.account(targetId)
        try fm.createDirectory(at: accountPaths.home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: accountPaths.uploads, withIntermediateDirectories: true)
        try fm.createDirectory(at: accountPaths.outbox, withIntermediateDirectories: true)

        // Preserve TDLib encryption key under per-account name, leaving legacy key intact.
        let perAccountKey = Secrets.databaseKeyAccount(for: targetId)
        if try secrets.read(perAccountKey) == nil, let legacyKey = try secrets.read(Secrets.databaseKeyAccount) {
            try secrets.write(perAccountKey, legacyKey)
        }

        // Move SQLite database + WAL/SHM journal files atomically together.
        if fm.fileExists(atPath: paths.database.path) && !fm.fileExists(atPath: accountPaths.database.path) {
            try fm.moveItem(at: paths.database, to: accountPaths.database)
            for suffix in ["-wal", "-shm"] {
                let src = URL(filePath: paths.database.path + suffix)
                let dst = URL(filePath: accountPaths.database.path + suffix)
                if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) {
                    try fm.moveItem(at: src, to: dst)
                }
            }
        }

        // Move TDLib directory intact (preserves session with zero re-login).
        if fm.fileExists(atPath: paths.tdlib.path) && !fm.fileExists(atPath: accountPaths.tdlib.path) {
            try fm.moveItem(at: paths.tdlib, to: accountPaths.tdlib)
        }
        try fm.createDirectory(at: accountPaths.tdlibFiles, withIntermediateDirectories: true)

        // Move in-flight uploads (keep root outbox/ in place for legacy compat).
        if fm.fileExists(atPath: paths.uploads.path) {
            let entries = (try? fm.contentsOfDirectory(at: paths.uploads, includingPropertiesForKeys: nil)) ?? []
            for entry in entries {
                let dst = accountPaths.uploads.appending(path: entry.lastPathComponent)
                if !fm.fileExists(atPath: dst.path) {
                    try fm.moveItem(at: entry, to: dst)
                }
            }
            if ((try? fm.contentsOfDirectory(atPath: paths.uploads.path)) ?? []).isEmpty {
                try? fm.removeItem(at: paths.uploads)
            }
        }

        // Rewrite cached media.local_path prefixes so cached files stay hot.
        if fm.fileExists(atPath: accountPaths.database.path) {
            do {
                let store = try Store.open(databaseURL: accountPaths.database)
                let pairs: [(String, String)] = [
                    (withTrailingSlash(paths.tdlib.standardizedFileURL.path), withTrailingSlash(accountPaths.tdlib.standardizedFileURL.path)),
                    (withTrailingSlash(paths.tdlib.resolvingSymlinksInPath().path), withTrailingSlash(accountPaths.tdlib.resolvingSymlinksInPath().path)),
                ]
                var rewritten = 0
                for (oldPrefix, newPrefix) in pairs {
                    rewritten += try await store.rewriteMediaLocalPathPrefix(from: oldPrefix, to: newPrefix)
                }
                if rewritten > 0 {
                    logger.info("rewrote \(rewritten) cached media path(s) for account \(targetId)")
                }
            } catch {
                logger.warning("media local_path rewrite skipped: \(error)")
            }
        }

        // Commit accounts.json atomically if not yet written.
        let registry: AccountRegistry
        if fm.fileExists(atPath: paths.accountsRegistry.path) {
            registry = try AccountRegistry.load(from: paths.accountsRegistry)
        } else {
            registry = AccountRegistry(
                primaryAccountId: targetId,
                accounts: [AccountRecord(id: targetId, label: nil, createdAt: clock.now)]
            )
            try registry.save(to: paths.accountsRegistry)
        }

        // Remove checkpoint marker last.
        try? fm.removeItem(at: paths.migrationState)
        logger.info("multi-account migration complete (primary: \(registry.primaryAccountId ?? "none"))")
        return registry
    }

    private static func writeCheckpoint(accountId: String, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = JSONValue.object(["account_id": .string(accountId)]).serialized()
        let temp = url.appendingPathExtension("tmp")
        try data.write(to: temp, options: [.atomic])
        _ = try fm.replaceItemAt(url, withItemAt: temp)
    }

    private static func removeEmptyLegacyTDLib(at tdlibURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tdlibURL.path) else { return }
        let filesURL = tdlibURL.appending(path: "files", directoryHint: .isDirectory)
        if fm.fileExists(atPath: filesURL.path),
           ((try? fm.contentsOfDirectory(atPath: filesURL.path)) ?? []).isEmpty {
            try? fm.removeItem(at: filesURL)
        }
        if ((try? fm.contentsOfDirectory(atPath: tdlibURL.path)) ?? []).isEmpty {
            try? fm.removeItem(at: tdlibURL)
        }
    }

    private static func withTrailingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }
}
