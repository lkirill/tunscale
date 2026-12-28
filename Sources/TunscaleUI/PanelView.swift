import SwiftUI
import TunscaleCore

public struct PanelView: View {
    @Bindable var model: PanelModel
    public init(model: PanelModel) { self.model = model }

    public var body: some View {
        let limit = min(660, (NSScreen.main?.visibleFrame.height ?? 800) - 130)
        VStack(spacing: 8) {
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }.frame(height: limit)
            }
            .frame(maxHeight: limit)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(9)
        .frame(width: 300)
        // MenuPanel supplies the system backdrop for the entire panel.
        .font(.system(size: 13))
        .controlSize(.small)
        .buttonStyle(.bordered)
        .textFieldStyle(.roundedBorder)
        .task(id: model.page) {
            if [.diagnostics, .dns, .routesSummary].contains(model.page) { await model.refreshNetwork() }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let status = model.daemon.status {
                DaemonPanel(model: model, rust: model.daemon, status: status)
            } else {
                DaemonSetupPanel(model: model, rust: model.daemon)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DashboardLink: View {
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Text(title).fixedSize()
                Spacer(minLength: 4)
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.leading, 50).padding(.trailing, 8)
            .frame(height: 25).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct TailscaleShortcut: View {
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.medium)
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 45)
            .background(.secondary.opacity(0.10), in: .rect(cornerRadius: 10))
            .contentShape(.rect(cornerRadius: 10))
        }
        .buttonStyle(.plain).help("\(title) · \(detail)")
    }
}

struct ConnectionRow: View {
    let model: PanelModel
    let title: String
    let logo: VPNLogo
    let status: String
    let address: String
    var available = true
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 9) {
            Button { isOn.toggle() } label: {
                logo
                    .foregroundStyle(isOn ? Color.white : .secondary)
                    .frame(width: 33, height: 33)
                    .background(isOn ? Color.accentColor : Color.secondary.opacity(0.13), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain).disabled(!available)
            .help((isOn ? "Disconnect " : "Connect ") + title)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold)
                HStack(spacing: 4) {
                    Text(status).layoutPriority(1)
                    if !address.isEmpty {
                        Text("·")
                        Button(model.copied == address ? "Copied" : address) { model.copyText(address) }
                            .buttonStyle(.plain).monospacedDigit().help("Copy IP address")
                    }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Toggle(title, isOn: $isOn).toggleStyle(.switch).labelsHidden().disabled(!available)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
    }
}

struct VPNAuthForm: View {
    @Bindable var model: PanelModel
    @Bindable var vpn: VPNStore
    let prompt: VPNPrompt
    let canSubmit: Bool
    let cancel: () -> Void
    let send: () -> Void

    var body: some View {
        let usesOTPOnly = vpn.otpOnly && prompt.allowsOTPOnly
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if prompt.allowsOTPOnly {
                HStack {
                    Tile(symbol: usesOTPOnly ? "key" : "lock", color: Palette.link)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(usesOTPOnly ? "One-time code" : "Sign in").font(.headline)
                        if usesOTPOnly, let name = vpn.otpUsername {
                            Text(name).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    Text("OTP only").font(.caption).foregroundStyle(.secondary)
                    Toggle("OTP only", isOn: $vpn.otpOnly).toggleStyle(.switch).labelsHidden()
                        .onChange(of: vpn.otpOnly) { model.vpnPassword = ""; model.vpnCode = "" }
                }
            }
            if usesOTPOnly {
                if vpn.otpUsername == nil {
                    TextField("Username", text: $model.vpnUser).textContentType(.username)
                }
            } else if prompt.needsPassword {
                TextField("Username", text: $model.vpnUser).textContentType(.username)
                SecureField("Password", text: $model.vpnPassword).onSubmit(send)
            }
            if let challenge = prompt.challenge {
                Text(challenge).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if usesOTPOnly || prompt.challenge != nil {
                CodeField(code: $model.vpnCode, focusOnShow: !prompt.needsPassword || usesOTPOnly && vpn.otpUsername != nil, submit: send)
            }
            if !usesOTPOnly && prompt.needsPassword { Toggle("Save login in Keychain", isOn: $model.vpnSave) }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                Button("Connect", action: send).buttonStyle(.borderedProminent).disabled(!canSubmit)
            }
        }
        .padding(.horizontal, 8).controlSize(.regular)
    }
}

struct ProfilesPage: View {
    let model: PanelModel

    var body: some View {
        let daemon = model.daemon.status?.openvpn
        let current = model.vpns.items.first {
            $0.id == (daemon?.active == true ? daemon?.profile : model.daemon.profile)
        } ?? model.vpns.items.first
        let active = daemon?.active == true
        PageTitle(title: "OpenVPN") { back() }
        Divider()
        VStack(spacing: 0) {
            ForEach(model.vpns.items) { item in
                let selected = item.id == current?.id
                Button {
                    if !selected {
                        if active { Task { await model.daemon.setOpenVPN(model, vpn: item, on: true) } }
                        else { model.daemon.select(item) }
                    }
                    back()
                } label: {
                    PanelLine(title: item.id, symbol: "lock", color: selected ? Palette.link : .secondary) {
                        if selected {
                            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Palette.link)
                        } else if active {
                            Text("Connect").foregroundStyle(Palette.link)
                        }
                    }
                    .background(Color.accentColor.opacity(selected ? 0.075 : 0), in: .rect(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        if let current {
            Divider()
            PanelAction(title: active ? "Disconnect" : "Connect", symbol: "power") {
                Task { await model.daemon.setOpenVPN(model, vpn: current, on: !active) }
                back()
            }
        }
        if active {
            Text("Choosing another profile disconnects this VPN and connects the new one.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
        }
    }

    private func back() {
        model.page = .main
        model.daemon.screen = .home
    }
}

struct VPNPage: View {
    @Bindable var model: PanelModel
    let id: String

    var body: some View {
        PageTitle(title: id, backTitle: "OpenVPN") { model.page = .profilesSettings; model.confirmingVPNRemoval = false }
        if let vpn = model.vpns.items.first(where: { $0.id == id }) {
            PanelSection(title: "Authentication") {
                ToggleRow(title: "OTP only", isOn: vpn.otpOnly) { vpn.otpOnly = $0 }
                if vpn.otpOnly || vpn.otpUsername != nil {
                    credential("OTP username", user: vpn.otpUsername) { vpn.forgetOTPUsername() }
                }
                credential("Keychain login", user: vpn.savedUser) { vpn.forgetLogin() }
                if vpn.otpOnly {
                    Text("Each connection uses a fresh code. Saved passwords are ignored.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 9).padding(.bottom, 5)
                }
            }
            if model.confirmingVPNRemoval {
                Divider()
                Text("This disconnects the VPN and deletes its configuration and saved login. Your .ovpn file stays.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel") { model.confirmingVPNRemoval = false }
                    Button("Remove", role: .destructive) { Task { await model.removeVPN(vpn) } }
                }
            } else {
                PanelSection(title: "Configuration") {
                    PanelAction(title: "Replace File…", symbol: "doc.badge.arrow.up") { Task { await model.addVPN(replacing: id) } }
                    PanelAction(title: "Remove…", symbol: "trash", destructive: true) { model.confirmingVPNRemoval = true }
                }
                .disabled(model.daemon.busy || (model.daemon.status?.openvpn.active == true && model.daemon.status?.openvpn.profile == id))
            }
        }
    }

    private func credential(_ title: String, user: String?, forget: @escaping () -> Void) -> some View {
        PanelLine(title: title) {
            Text(user ?? "None").foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
            if user != nil { Button("Forget", action: forget).buttonStyle(.plain).foregroundStyle(Palette.link) }
        }
    }
}

struct ErrorBar: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 4)
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
    }
}
