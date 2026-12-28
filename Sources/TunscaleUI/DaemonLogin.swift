import SwiftUI
import TunscaleCore

/// One interactive request at a time. Codes are sent once and never reach Keychain.
@Observable @MainActor
final class DaemonLogin {
    private enum Pending {
        case username(String)
        case login(VPNLogin?)
    }
    private var pending: Pending?
    private var cached: VPNLogin?
    private var item: VPNStore?
    private var initiated = false
    private(set) var promptID: UInt64?
    private(set) var prompt: VPNPrompt?
    private var failedProfile: String?

    func begin(_ vpn: VPNStore) {
        reset()
        item = vpn
        initiated = true
    }

    func reset() {
        item = nil
        pending = nil
        initiated = false
        promptID = nil
        prompt = nil
        cached = nil
    }

    func observe(_ link: RustStatus.Link) {
        guard let item else { return }
        guard link.profile == item.id else { reset(); return }
        if link.state == "up" {
            switch pending {
            case .username(let name): item.rememberOTPUsername(name)
            case .login(let value): item.rememberLogin(value)
            case nil: break
            }
            failedProfile = nil
            reset()
        } else if !link.active {
            if link.state == "failed" { failedProfile = item.id }
            reset()
        } else if link.prompt_id != promptID {
            prompt = nil
            cached = nil
            promptID = nil
        }
    }

    func prepare(_ link: RustStatus.Link, vpn: VPNStore, model: PanelModel) async {
        guard let id = link.prompt_id, link.profile == vpn.id, promptID != id else { return }
        if item !== vpn { reset(); item = vpn }
        promptID = id
        model.vpnPassword = ""
        model.vpnCode = ""
        model.vpnUser = vpn.savedUser ?? ""
        model.vpnSave = true
        let codeOnly = link.code_only == true
        let useSaved = initiated && !codeOnly && !vpn.otpOnly && failedProfile != vpn.id && vpn.savedUser != nil
        initiated = false
        if useSaved {
            let login = await vpn.savedLogin()
            guard promptID == id, model.daemon.status?.openvpn.prompt_id == id, !vpn.otpOnly else { return }
            cached = login
        }
        prompt = VPNPrompt(challenge: link.challenge, codeOnly: codeOnly, loginKnown: cached != nil)
        if cached != nil && link.challenge == nil { await submit(model, vpn: vpn) }
    }

    func canSubmit(_ model: PanelModel, vpn: VPNStore) -> Bool {
        guard let prompt, item === vpn else { return false }
        if prompt.allowsOTPOnly && vpn.otpOnly {
            return !(vpn.otpUsername ?? model.vpnUser).isEmpty && !model.vpnCode.isEmpty
        }
        return (!prompt.needsPassword || (!model.vpnUser.isEmpty && !model.vpnPassword.isEmpty))
            && (prompt.challenge == nil || !model.vpnCode.isEmpty)
    }

    func answer(_ model: PanelModel, vpn: VPNStore) -> RustRequest? {
        guard let id = promptID, let prompt, canSubmit(model, vpn: vpn) else { return nil }
        var login = RustRequest.Login()
        if prompt.allowsOTPOnly && vpn.otpOnly {
            let name = vpn.otpUsername ?? model.vpnUser
            login.username = name
            login.password = model.vpnCode
            pending = .username(name)
        } else {
            if prompt.needsPassword {
                login.username = model.vpnUser
                login.password = model.vpnPassword
                pending = .login(model.vpnSave ? VPNLogin(user: model.vpnUser, password: model.vpnPassword) : nil)
            } else if let cached {
                login.username = cached.user
                login.password = cached.password
            }
            if prompt.challenge != nil { login.otp = model.vpnCode }
        }
        cached = nil
        model.vpnPassword = ""
        model.vpnCode = ""
        return RustRequest(answer: id, profile: vpn.id, login: login)
    }

    func submit(_ model: PanelModel, vpn: VPNStore) async {
        let rust = model.daemon
        guard !rust.busy, !rust.lost, rust.status?.openvpn.prompt_id == promptID,
              let request = answer(model, vpn: vpn) else { return }
        await rust.perform(request)
        if rust.status?.openvpn.prompt_id == promptID, promptID != nil {
            pending = nil
            prompt = VPNPrompt(challenge: rust.status?.openvpn.challenge,
                               codeOnly: rust.status?.openvpn.code_only == true, loginKnown: false)
        }
    }
}

extension DaemonModel {
    package func prepareLogin(_ model: PanelModel, vpn: VPNStore) async {
        guard let link = status?.openvpn else { return }
        await auth.prepare(link, vpn: vpn, model: model)
    }

    func setOpenVPN(_ model: PanelModel, vpn: VPNStore, on: Bool) async {
        guard !busy, !lost, let live = status else { return }
        screen = .home
        model.vpnPassword = ""
        model.vpnCode = ""
        if live.openvpn.active {
            await perform(RustRequest("down", vpn: "openvpn"))
            guard status?.openvpn.state == "down" else { return }
        }
        guard on else { return }
        select(vpn)
        auth.begin(vpn)
        var login = RustRequest.Login()
        login.interactive = true
        await perform(RustRequest(openVPN: vpn.id, server: chosenServer(for: vpn.id), login: login))
    }
}
