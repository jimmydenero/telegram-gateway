import ArgumentParser
import Foundation
import GatewayCore
import QRCode

/// `tgw accounts`: list, add (with interactive sign-in), set primary, label, or remove Telegram
/// accounts managed by the running gateway daemon.
struct AccountsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "accounts",
        abstract: "Manage Telegram accounts in the running gateway daemon.",
        subcommands: [List.self, Add.self, Primary.self, Label.self, Remove.self],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List all Telegram accounts.")

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let client = try Admin.client()
            let json = try Admin.check(try await client.get("/v1/accounts"))
            if output.json { print(json.pretty()); return }
            let accounts = json["accounts"]?.arrayValue ?? []
            if accounts.isEmpty {
                print("no accounts; run `tgw accounts add` to sign in")
                return
            }
            Admin.table(["id", "primary", "label", "state", "connection", "account", "monitored", "head_seq"], accounts.map { item in
                let id = item["id"]?.stringValue ?? ""
                let primary = item["is_primary"]?.boolValue == true ? "*" : ""
                let label = item["label"]?.stringValue ?? "-"
                let state = item["state"]?.stringValue ?? item["tdlib"]?["auth_state"]?.stringValue ?? "?"
                let conn = item["tdlib"]?["connection_state"]?.stringValue ?? "?"
                let acct: String
                if let a = item["account"], !a.isNull {
                    let name = a["display_name"]?.stringValue ?? ""
                    let user = a["username"]?.stringValue.map { " (@\($0))" } ?? ""
                    acct = "\(name)\(user)"
                } else {
                    acct = "-"
                }
                let monitored = String(item["monitored_chat_count"]?.intValue ?? item["chats"]?.intValue ?? 0)
                let seq = String(item["head_seq"]?.intValue ?? 0)
                return [id, primary, label, state, conn, acct, monitored, seq]
            })
        }
    }

    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a new account slot and sign in (QR by default, or --phone)."
        )

        @Option(help: "Optional human-readable label (e.g. Work).")
        var label: String?

        @Option(help: "Phone number in international format (+15551234567). Uses code/password login instead of QR.")
        var phone: String?

        @Flag(help: "Draw the QR code with full-size blocks instead of half-blocks.")
        var largeQr = false

        @Flag(help: "Create the account slot without starting interactive login.")
        var noLogin = false

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let client = try Admin.client()
            var body: JSONObjectValue = [:]
            if let label { body["label"] = .string(label) }
            let created = try Admin.check(try await client.post("/v1/accounts", .object(body)))
            guard let accountId = created["account"]?["id"]?.stringValue else {
                throw CLIError("daemon did not return an account id")
            }
            if noLogin {
                if output.json { print(created.pretty()) } else { print("created account \(accountId)") }
                return
            }
            if !output.json { print("created account \(accountId)") }
            try await driveDaemonLogin(client: client, accountId: accountId, phone: phone, largeQr: largeQr, jsonOutput: output.json)
        }
    }

    struct Primary: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Make an account the primary account for legacy /v1/* routes.")

        @Argument(help: "Account id, label, @username, or user id.")
        var account: String

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let client = try Admin.client()
            guard let id = try await Admin.resolveAccountId(account, client: client) else {
                throw CLIError("account is required")
            }
            let json = try Admin.check(try await client.patch("/v1/accounts/\(id)", ["primary": true]))
            if output.json { print(json.pretty()); return }
            print("primary account is now \(id)")
        }
    }

    struct Label: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Set or clear an account's human-readable label.")

        @Argument(help: "Account id, label, @username, or user id.")
        var account: String

        @Argument(help: "New label (pass empty string to clear).")
        var label: String

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let client = try Admin.client()
            guard let id = try await Admin.resolveAccountId(account, client: client) else {
                throw CLIError("account is required")
            }
            let value: JSONValue = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .null : .string(label)
            let json = try Admin.check(try await client.patch("/v1/accounts/\(id)", ["label": value]))
            if output.json { print(json.pretty()); return }
            print("updated label for \(id): \(json["account"]?["label"]?.stringValue ?? "(none)")")
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Log out and permanently delete an account and its local data.")

        @Argument(help: "Account id, label, @username, or user id.")
        var account: String

        @Flag(name: .shortAndLong, help: "Remove without asking for confirmation.")
        var yes = false

        @Flag(help: "Skip network logOut and remove local files immediately.")
        var force = false

        func run() async throws {
            let client = try Admin.client()
            guard let id = try await Admin.resolveAccountId(account, client: client) else {
                throw CLIError("account is required")
            }
            if !yes {
                let answer = try Prompt.line("Permanently remove account \(id) and all of its local data? [y/N] ")
                guard ["y", "yes"].contains(answer.lowercased()) else {
                    print("cancelled")
                    return
                }
            }
            let path = "/v1/accounts/\(id)" + (force ? "?force=true" : "")
            _ = try Admin.check(try await client.delete(path))
            print("removed account \(id)")
        }
    }

    /// Drives `/v1/accounts/<id>/admin/auth/*` interactively over the daemon API.
    static func driveDaemonLogin(client: GatewayClient, accountId: String, phone: String?, largeQr: Bool, jsonOutput: Bool) async throws {
        let authBase = "/v1/accounts/\(accountId)/admin/auth"
        var lastQrLink: String?
        var requestedInitial = false

        while true {
            let info = try Admin.check(try await client.get(authBase))
            if let error = info["error"], !error.isNull {
                let code = error["code"]?.stringValue ?? "auth_error"
                let message = error["message"]?.stringValue ?? "sign-in failed"
                throw CLIError("\(code): \(message)")
            }
            let state = info["auth_state"]?.stringValue ?? "unknown"
            switch state {
            case "ready":
                let status = try Admin.check(try await client.get("/v1/accounts/\(accountId)/admin/status"))
                if jsonOutput {
                    print(status.pretty())
                } else {
                    let acct = status["account"]
                    let name = acct?["display_name"]?.stringValue ?? accountId
                    let user = acct?["username"]?.stringValue.map { " (@\($0))" } ?? ""
                    print("\nSigned in to \(accountId) as \(name)\(user)")
                }
                return

            case "wait_phone_number":
                if !requestedInitial {
                    requestedInitial = true
                    if let phone {
                        print("Requesting a login code for \(phone)…")
                        _ = try Admin.check(try await client.post("\(authBase)/phone", ["phone_number": .string(phone)]))
                    } else {
                        _ = try Admin.check(try await client.post("\(authBase)/qr"))
                    }
                    continue
                }
                try await Task.sleep(for: .seconds(1))

            case "wait_other_device_confirmation", "wait_qr_confirmation":
                if let link = info["qr_link"]?.stringValue, link != lastQrLink {
                    let first = (lastQrLink == nil)
                    lastQrLink = link
                    print(first
                        ? "\nScan this with Telegram on your phone: Settings → Devices → Link Desktop Device"
                        : "\nThe previous code expired; here is a fresh one:")
                    print()
                    let qr = try QRCode.encode(link)
                    for line in qr.terminalLines(compact: !largeQr) { print(line) }
                    print("\nLink: \(link)")
                    print("Waiting for confirmation… (Ctrl-C to abort)")
                }
                try await Task.sleep(for: .seconds(2))

            case "wait_code":
                let code = try Prompt.line("Code from Telegram (SMS or another device): ")
                let reply = try await client.post("\(authBase)/code", ["code": .string(code)])
                if !reply.isSuccess {
                    if reply.errorCode == "duplicate_account" {
                        throw CLIError("\(reply.errorCode ?? "duplicate_account"): \(reply.errorMessage ?? "")")
                    }
                    warn("Rejected: \(reply.errorMessage ?? "wrong code"). Try again.")
                }

            case "wait_password":
                let hint = info["password_hint"]?.stringValue ?? ""
                let prompt = hint.isEmpty
                    ? "Two-step verification password: "
                    : "Two-step verification password (hint: \(hint)): "
                let password = try Prompt.secret(prompt)
                let reply = try await client.post("\(authBase)/password", ["password": .string(password)])
                if !reply.isSuccess {
                    if reply.errorCode == "duplicate_account" {
                        throw CLIError("\(reply.errorCode ?? "duplicate_account"): \(reply.errorMessage ?? "")")
                    }
                    warn("Rejected: \(reply.errorMessage ?? "wrong password"). Try again.")
                }

            case "wait_email_address":
                let email = try Prompt.line("Login email address: ")
                let reply = try await client.post("\(authBase)/email", ["email_address": .string(email)])
                if !reply.isSuccess { warn("Rejected: \(reply.errorMessage ?? "invalid email"). Try again.") }

            case "wait_email_code":
                let code = try Prompt.line("Code from the email: ")
                let reply = try await client.post("\(authBase)/email_code", ["code": .string(code)])
                if !reply.isSuccess { warn("Rejected: \(reply.errorMessage ?? "wrong code"). Try again.") }

            case "unknown", "wait_tdlib_parameters":
                try await Task.sleep(for: .milliseconds(500))

            default:
                throw CLIError("unexpected authorization state: \(state)")
            }
        }
    }
}
