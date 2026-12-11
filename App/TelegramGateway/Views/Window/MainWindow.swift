import AppKit
import SwiftUI

/// The main window. Setup and sign-in are a focused, centred flow with no sidebar; once
/// signed in (or when a set-up gateway is down) it is a split view: Overview, Chats, Apps,
/// Gateway.
struct MainWindowView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.showsSidebar {
                SplitRoot()
            } else {
                SetupFlowView()
            }
        }
        .frame(minWidth: PanelSize.windowMinimum.width, minHeight: PanelSize.windowMinimum.height)
        .background(WindowAccessor())
        .sheet(isPresented: Binding(get: { model.approval != nil && model.showsSidebar }, set: { if !$0 { model.cancelApproval() } })) {
            ApproveSheet()
                .environment(model)
        }
        .sheet(isPresented: Binding(get: { model.addingAccountId != nil && model.showsSidebar }, set: { if !$0 { Task { await model.cancelAddAccount() } } })) {
            AddAccountSheet()
                .environment(model)
        }
        .onAppear { model.windowOpened() }
        .onDisappear { model.windowClosed() }
    }
}

/// Sidebar and the selected section.
struct SplitRoot: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<AppModel.Section?>(get: { model.section }, set: { if let section = $0 { model.section = section } })) {
                if model.accounts.count > 1 {
                    Section("Account") {
                        Picker("Account", selection: Binding<String>(
                            get: { model.activeAccountId ?? model.accounts.first?.id ?? "" },
                            set: { id in Task { await model.selectAccount(id) } }
                        )) {
                            ForEach(model.accounts) { account in
                                HStack(spacing: 6) {
                                    Text(account.displayTitle)
                                    if account.isPrimary {
                                        Text("Primary")
                                            .font(TypeScale.secondary)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .tag(account.id)
                            }
                        }
                        .labelsHidden()
                    }
                }
                ForEach(AppModel.Section.allCases) { section in
                    Label(section.title, systemImage: section.symbol)
                        .badge(section == .apps ? model.pendingRequestCount : 0)
                        .tag(section)
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
            .safeAreaInset(edge: .bottom) { SidebarStatus() }
        } detail: {
            Group {
                switch model.section {
                case .overview: OverviewSection()
                case .chats: ChatsSection()
                case .apps: AppsSection()
                case .gateway: GatewaySection()
                }
            }
            .navigationTitle(model.section.title)
        }
    }
}

/// One dot and one phrase at the foot of the sidebar.
struct SidebarStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let headline = model.headline
        HStack(spacing: 6) {
            StatusDot(tone: headline.tone)
            Text(headline.phrase)
                .font(TypeScale.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Shown in Chats and Apps while the gateway cannot serve them.
struct GatewayUnavailable: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label(model.screen == .keyMissing ? "Can't control the gateway" : "Gateway not running", systemImage: "bolt.slash")
        } description: {
            Text("Overview has the way to fix it.")
        } actions: {
            Button("Go to Overview") { model.section = .overview }
        }
    }
}

// MARK: Window behaviour

/// An `LSUIElement` app has no Dock icon and no menu bar of its own. While the main window is
/// open the app becomes a regular app (Dock icon, Cmd-Tab, Edit and Window menus, so Cmd-V,
/// Cmd-W and Return work); when the window closes it goes back to living only in the menu bar.
/// Closing the window never quits the app.
@MainActor
final class WindowCoordinator {
    static let shared = WindowCoordinator()
    private weak var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    /// Called when the window's content is first placed in its `NSWindow`.
    func attach(_ window: NSWindow) {
        guard self.window !== window else { return }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        self.window = window
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { WindowCoordinator.shared.windowClosed() }
        }
        focus()
    }

    /// Brings the window to the front, for a first open and for every re-open.
    func focus() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func windowClosed() {
        NSApp.setActivationPolicy(.accessory)
    }
}

/// Hands the hosting `NSWindow` to the coordinator.
struct WindowAccessor: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !SnapshotFlags.isSnapshotRun else { return }
            MainActor.assumeIsolated { WindowCoordinator.shared.attach(window) }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {}
}

/// Whether this process was started to render snapshots (it then never changes its
/// activation policy or takes focus on its own).
enum SnapshotFlags {
    static let isSnapshotRun = CommandLine.arguments.contains("--snapshot")
}

/// Modal sign-in flow for connecting an additional Telegram account without leaving the window.
struct AddAccountSheet: View {
    @Environment(AppModel.self) private var model
    @State private var phone = ""
    @State private var code = ""
    @State private var password = ""
    @State private var email = ""
    @State private var emailCode = ""
    @State private var qrImage: CGImage?
    @State private var qrToken: String?

    private var authState: AuthState { model.addAccountAuth?.authState ?? .waitPhoneNumber }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: PanelSize.gap) {
                Text("Add Telegram account")
                    .font(TypeScale.screenTitle)

                switch authState {
                case .waitPhoneNumber, .waitQRConfirmation:
                    if model.addAccountMode == .phone { phoneStep } else { qrStep }
                case .waitCode:
                    codeStep
                case .waitPassword:
                    passwordStep
                case .waitEmailAddress:
                    emailStep
                case .waitEmailCode:
                    emailCodeStep
                case .ready:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Signed in! Finishing setup…").font(TypeScale.body)
                    }
                default:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing sign-in…").font(TypeScale.body)
                    }
                }

                if let error = model.addAccountError {
                    Card(tone: .failed) {
                        Text(error)
                            .font(TypeScale.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(PanelSize.windowMargin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            BottomBar {
                if model.addAccountBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { Task { await model.cancelAddAccount() } }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 460, height: 380)
        .task(id: model.addingAccountId) {
            while !Task.isCancelled, model.addingAccountId != nil {
                await model.refreshAddAccountAuth()
                if model.addAccountMode == .qr, authState == .waitPhoneNumber, !model.addAccountBusy, model.addAccountError == nil {
                    await model.requestAddAccountQR()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onAppear { refreshQR(model.addAccountAuth?.qrLink) }
        .onChange(of: model.addAccountAuth?.qrLink) { _, link in refreshQR(link) }
    }

    private var qrStep: some View {
        HStack(alignment: .center, spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.white)
                if let qrImage {
                    Image(decorative: qrImage, scale: 1)
                        .resizable()
                        .interpolation(.none)
                        .padding(12)
                        .accessibilityLabel("QR code for adding a Telegram account")
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 196, height: 196)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))

            VStack(alignment: .leading, spacing: 10) {
                Text("Scan with Telegram on your phone")
                    .font(TypeScale.rowTitle)
                Text("Settings → Devices → Link Desktop Device")
                    .font(TypeScale.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Refresh code") { Task { await model.requestAddAccountQR() } }
                    .disabled(model.addAccountBusy)
                Button("Use phone number instead") {
                    model.addAccountError = nil
                    model.addAccountMode = .phone
                }
                .buttonStyle(.link)
                .font(TypeScale.secondary)
            }
        }
    }

    private var phoneStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter the account's phone number with country code.")
                .font(TypeScale.body)
            TextField("", text: $phone, prompt: Text("+1 555 123 4567"))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .onSubmit { submitPhone() }
            HStack {
                Button("Use QR code instead") {
                    model.addAccountError = nil
                    model.addAccountMode = .qr
                }
                .buttonStyle(.link)
                Spacer()
                Button("Send code", action: submitPhone)
                    .buttonStyle(.borderedProminent)
                    .disabled(phone.trimmingCharacters(in: .whitespaces).count < 8 || model.addAccountBusy)
            }
        }
    }

    private var codeStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter the login code Telegram sent.")
                .font(TypeScale.body)
            TextField("", text: $code, prompt: Text("12345"))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .onSubmit { submitCode() }
            HStack {
                Button("Back") { Task { await model.restartAddAccountLogin(mode: .phone) } }
                    .buttonStyle(.link)
                Spacer()
                Button("Continue", action: submitCode)
                    .buttonStyle(.borderedProminent)
                    .disabled(code.trimmingCharacters(in: .whitespaces).count < 4 || model.addAccountBusy)
            }
        }
    }

    private var passwordStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter this account's two-step verification password.")
                .font(TypeScale.body)
            if let hint = model.addAccountAuth?.passwordHint, !hint.isEmpty {
                Text("Hint: \(hint)")
                    .font(TypeScale.secondary)
                    .foregroundStyle(.secondary)
            }
            SecureField("", text: $password, prompt: Text("Password"))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .onSubmit { submitPassword() }
            HStack {
                Button("Start over") { Task { await model.restartAddAccountLogin(mode: .qr) } }
                    .buttonStyle(.link)
                Spacer()
                Button("Sign in", action: submitPassword)
                    .buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty || model.addAccountBusy)
            }
        }
    }

    private var emailStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter this account's login email.")
                .font(TypeScale.body)
            TextField("", text: $email, prompt: Text("you@example.com"))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
            HStack {
                Spacer()
                Button("Continue") { Task { await model.submitAddAccountEmail(email) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!email.contains("@") || model.addAccountBusy)
            }
        }
    }

    private var emailCodeStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter the email login code.")
                .font(TypeScale.body)
            TextField("", text: $emailCode, prompt: Text("Code"))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
            HStack {
                Spacer()
                Button("Continue") { Task { await model.submitAddAccountEmailCode(emailCode) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(emailCode.trimmingCharacters(in: .whitespaces).isEmpty || model.addAccountBusy)
            }
        }
    }

    private func submitPhone() {
        guard phone.trimmingCharacters(in: .whitespaces).count >= 8, !model.addAccountBusy else { return }
        Task { await model.submitAddAccountPhone(phone) }
    }

    private func submitCode() {
        guard code.trimmingCharacters(in: .whitespaces).count >= 4, !model.addAccountBusy else { return }
        Task { await model.submitAddAccountCode(code) }
    }

    private func submitPassword() {
        guard !password.isEmpty, !model.addAccountBusy else { return }
        Task {
            await model.submitAddAccountPassword(password)
            if model.addAccountError != nil { password = "" }
        }
    }

    private func refreshQR(_ link: String?) {
        guard let link, LoginLink.isValid(link) else {
            qrImage = nil
            qrToken = nil
            return
        }
        let token = LoginLink.token(from: link)
        guard token != qrToken else { return }
        qrToken = token
        qrImage = QRCodeImage.make(link, scale: 8)
    }
}

#Preview("Window") {
    MainWindowView()
        .environment(AppModel.preview(.loggedIn))
        .frame(width: 820, height: 560)
}
