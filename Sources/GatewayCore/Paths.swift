import Foundation

/// Where the gateway keeps its data. Default `~/Library/Application Support/TelegramGateway/`;
/// the `TGW_HOME` environment variable overrides it (development: a second gateway).
///
/// ```
/// <home>/
///   config.json              port, retention, media cache size, api_id / api_hash
///   accounts.json            multi-account registry and primary_account_id
///   accounts/<account_id>/
///     tdlib/                 TDLib's own directory (td.binlog, db.sqlite, files/)
///     gateway.sqlite         the account's store (monitored chats, grants, event log, cursors)
///     uploads/               files being sent, deleted once Telegram answers
///     outbox/                big files an app put here to send by path (`media.file_path`)
///   logs/                    launchd stdout/stderr
///   outbox/                  legacy shared outbox directory (still accepted by every account)
///   daemon.lock              held (flock) by whichever process owns TDLib
///   secrets.json             TDLib database keys and admin token (file secret store, mode 0600)
/// ```
public struct Paths: Sendable, Equatable {
    public let home: URL

    public init(home: URL) {
        self.home = home
    }

    /// `TGW_HOME` from the environment, else the default under Application Support.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Paths {
        if let custom = environment["TGW_HOME"], !custom.isEmpty {
            return Paths(home: URL(filePath: custom, directoryHint: .isDirectory))
        }
        return Paths(home: defaultHome)
    }

    public static var defaultHome: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appending(path: "TelegramGateway", directoryHint: .isDirectory)
    }

    /// Legacy single-account TDLib directory (migrated to `accounts/default/tdlib/` on startup).
    public var tdlib: URL { home.appending(path: "tdlib", directoryHint: .isDirectory) }
    public var tdlibFiles: URL { tdlib.appending(path: "files", directoryHint: .isDirectory) }
    public var config: URL { home.appending(path: "config.json") }
    /// Legacy single-account SQLite path (migrated to `accounts/default/gateway.sqlite` on startup).
    public var database: URL { home.appending(path: "gateway.sqlite") }
    public var logs: URL { home.appending(path: "logs", directoryHint: .isDirectory) }
    /// Legacy root upload staging directory (migrated to `accounts/default/uploads/` on startup).
    public var uploads: URL { home.appending(path: "uploads", directoryHint: .isDirectory) }
    /// Where an app on this Mac puts a big file for a send that names it by `media.file_path`
    /// (docs/api.md "Sending a file by path"); the gateway moves it into `uploads/` to send it.
    public var outbox: URL { home.appending(path: "outbox", directoryHint: .isDirectory) }
    public var lock: URL { home.appending(path: "daemon.lock") }
    /// The file secret store (docs/development.md "Secrets").
    public var secrets: URL { home.appending(path: "secrets.json") }
    /// Root directory containing isolated per-account subdirectories (`accounts/<account_id>/`).
    public var accountsDir: URL { home.appending(path: "accounts", directoryHint: .isDirectory) }
    /// Atomic JSON registry of accounts and `primary_account_id`.
    public var accountsRegistry: URL { home.appending(path: "accounts.json") }
    /// Crash-recovery checkpoint written while migrating a legacy single-account home.
    public var migrationState: URL { home.appending(path: ".migration-state.json") }

    /// Isolated paths for one account slot under `<home>/accounts/<account_id>/`.
    public func account(_ accountId: String) -> AccountPaths {
        AccountPaths(home: accountsDir.appending(path: accountId, directoryHint: .isDirectory), accountId: accountId)
    }

    /// Creates the top-level data directories if they do not exist.
    public func prepare() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: accountsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    }
}

/// Isolated on-disk storage for a single Telegram account inside `accounts/<account_id>/`.
public struct AccountPaths: Sendable, Equatable {
    public let home: URL
    public let accountId: String

    public init(home: URL, accountId: String) {
        self.home = home
        self.accountId = accountId
    }

    public var tdlib: URL { home.appending(path: "tdlib", directoryHint: .isDirectory) }
    public var tdlibFiles: URL { tdlib.appending(path: "files", directoryHint: .isDirectory) }
    public var database: URL { home.appending(path: "gateway.sqlite") }
    public var uploads: URL { home.appending(path: "uploads", directoryHint: .isDirectory) }
    public var outbox: URL { home.appending(path: "outbox", directoryHint: .isDirectory) }

    public func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: tdlibFiles, withIntermediateDirectories: true)
        try fm.createDirectory(at: uploads, withIntermediateDirectories: true)
        try fm.createDirectory(at: outbox, withIntermediateDirectories: true)
    }
}
