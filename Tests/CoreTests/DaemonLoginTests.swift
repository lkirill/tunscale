import Foundation
import SystemConfiguration
import Testing
@testable import TunscaleCore
@testable import TunscaleUI

@MainActor private struct FakeLoginItem: LoginItem {
    let isEnabled = true
    func set(_ on: Bool) {}
}

@MainActor struct DaemonLoginTests {
    let vault = FakeVault()
    let model: PanelModel
    let vpn: VPNStore
    var auth: DaemonLogin { model.daemon.auth }

    init() {
        let v = vault
        model = PanelModel(vpns: VPNList { VPNStore(id: $0, vault: v) },
                           loginItem: FakeLoginItem()) { _ in }
        vpn = VPNStore(id: "demo", vault: v)
    }

    private func link(_ state: String, _ extra: String = "") throws -> RustStatus.Link {
        let json = """
        {"api":1,"pid":1,"native":true,"overlaps":[],"tailscale":{"state":"down"},
         "openvpn":{"profile":"demo","state":"\(state)"\(extra)}}
        """
        let status = try JSONDecoder().decode(RustStatus.self, from: Data(json.utf8))
        model.daemon.status = status
        return status.openvpn
    }

    @Test func serverSelectionIsScopedAndOptional() throws {
        let json = #"{"api":1,"pid":1,"native":true,"overlaps":[],"profile_servers":{"demo":{"count":6,"random":true},"office":{"count":2,"random":false}},"tailscale":{"state":"down"},"openvpn":{"state":"up","profile":"demo","server_attempts":[5,1,3],"remote_number":3,"remote_count":6}}"#
        let status = try JSONDecoder().decode(RustStatus.self, from: Data(json.utf8))
        model.daemon.status = status
        #expect(status.profile_servers?["demo"]?.random == true)
        #expect(status.openvpn.attemptOrder == "5 → 1 → 3")
        model.daemon.chooseServer(4, for: "demo")
        #expect(model.daemon.chosenServer(for: "office") == nil)
        #expect(model.daemon.chosenServer(for: "demo") == 4)
        func request() throws -> [String: Any] {
            let cmd = RustRequest(openVPN: "demo", server: model.daemon.chosenServer(for: "demo"), login: .init())
            return try JSONSerialization.jsonObject(with: JSONEncoder().encode(cmd)) as! [String: Any]
        }
        let manual = try request()
        #expect(manual["server_number"] as? Int == 4)
        model.daemon.chooseServer(nil, for: "demo")
        let auto = try request()
        #expect(auto["server_number"] == nil)
        model.daemon.chooseServer(7, for: "demo")
        #expect(model.daemon.chosenServer(for: "demo") == nil)
    }

    @Test func externalTailscaleOnlyBlocksMesh() async throws {
        let rust = model.daemon
        #expect(ExternalTailscale.classify([.disconnected], appRunning: true) == .inactive)
        #expect(ExternalTailscale.classify([.connected], appRunning: false) == .connected)
        #expect(ExternalTailscale.classify([.connecting, .disconnected], appRunning: true) == .changing)
        #expect(ExternalTailscale.classify([.disconnecting], appRunning: false) == .changing)
        #expect(ExternalTailscale.classify([.invalid], appRunning: false) == .unknown)
        #expect(ExternalTailscale.classify([], appRunning: false) == .inactive)
        for state in [ExternalTailscale.connected, .changing, .unknown] {
            rust.readExternalTailscale = { state }
            rust.refreshExternalTailscale()
            #expect(!rust.available(mesh: true, active: false, hasProfile: true))
            #expect(rust.available(mesh: false, active: false, hasProfile: true))
            #expect(!rust.available(mesh: false, active: false, hasProfile: false))
            #expect(rust.available(mesh: true, active: true, hasProfile: false))
        }
        rust.readExternalTailscale = { .inactive }
        rust.refreshExternalTailscale()
        #expect(rust.available(mesh: true, active: false, hasProfile: false))
        #expect(!RustRequest(openVPN: "demo", server: nil, login: .init()).startsTailscale)
        #expect(!RustRequest("down", vpn: "tailscale").startsTailscale)
        #expect(RustRequest("up", vpn: "tailscale").startsTailscale)
    }

    @Test func serviceSocketAppearsAfterLaunch() async throws {
        _ = try link("down")
        let ready = try #require(model.daemon.status)
        var calls = 0
        let result = await DaemonModel.waitForStatus(wait: true, delay: .milliseconds(1)) {
            calls += 1
            if calls < 3 { throw SetupError.failed("Starting") }
            return ready
        }
        #expect(result?.pid == ready.pid)
        #expect(calls == 3)
        let missing = await DaemonModel.waitForStatus(wait: false) {
            calls += 1
            throw SetupError.failed("Unavailable")
        }
        #expect(missing == nil)
        #expect(calls == 4)
    }

    @Test func replacedExecutableRequiresReopening() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("old".utf8).write(to: url)
        let executable = LaunchExecutable(path: url.path)
        #expect(!executable.replaced)
        try Data("new".utf8).write(to: url, options: .atomic)
        #expect(executable.replaced)
        #expect(!LaunchExecutable(path: url.path).replaced)
    }

    @Test func serverPositionUsesProfileOrder() throws {
        let linkInfo = try link("up", #","remote_number":5,"remote_count":6"#)
        #expect(linkInfo.serverPosition == "5 of 6")
        let single = try link("up", #","remote_number":1,"remote_count":1"#)
        #expect(single.serverPosition == nil)
        let older = try link("up")
        #expect(older.serverPosition == nil)
    }

    @Test func incomingTrafficIsOptionalAndDistinguishesServiceMessages() throws {
        let old = try link("up")
        #expect(old.ingress == nil)
        let fields = #","ingress":{"frames":558,"last_frame":1,"last_keepalive":1,"last_gateway":52,"data":545,"control":1,"occ":1,"queued":501,"writes":{"packets":501,"errors":0,"last":98},"bad_control":0,"malformed":0,"no_key":0,"open_failed":0,"framing":0,"since_payload":{"frames":20,"bytes":800,"data":20,"control":0,"keepalives":19,"occ":1}}"#
        let current = try link("up", fields)
        #expect(current.ingress?.writes?.packets == 501)
        #expect(current.ingress?.last_gateway == 52)
        #expect(current.ingress?.since_payload?.summary == "Service traffic only")
        let rejected = try link("up", fields.replacingOccurrences(of: #""keepalives":19"#, with: #""keepalives":18"#))
        #expect(rejected.ingress?.since_payload?.summary == "Frames received")
    }

    @Test func dataChannelWarningClearsOnlyWhenRecovered() throws {
        let fields = #","mtu":1400,"auth_updates":2,"outbound":{"packets":200,"other_source":1,"invalid_length":0,"checksum_mismatch":0,"over_mtu":0,"fragments":3,"max_size":1399},"rx":5258,"tx":1194,"keepalives":32,"drops":0,"channel":{"state":"stalled","uptime":1630,"last_rx":98,"unanswered":89,"renewals":1,"last_renewal":16}"#
        let tunnel = try link("up", fields + #","gateway_check":"answered","send_errors":2,"receive_errors":1"#)
        #expect(tunnel.gatewayResult == "Reply received")
        #expect(tunnel.send_errors == 2 && tunnel.receive_errors == 1)
        #expect(tunnel.active && tunnel.stalled)
        #expect(tunnel.label == "No replies")
        #expect(tunnel.mtu == 1400 && tunnel.auth_updates == 2)
        #expect(tunnel.outbound?.other_source == 1 && tunnel.outbound?.max_size == 1399)
        #expect(tunnel.channel?.renewals == 1)
        #expect(tunnel.keepalives == 32)
        #expect(model.daemon.icon == .attention)
        #expect(model.daemon.status?.connectionSummary == "OpenVPN needs attention")
        let recovered = try link("up", fields.replacingOccurrences(of: "stalled", with: "receiving"))
        #expect(!recovered.stalled)
        #expect(model.daemon.icon == .connected)
        #expect(model.daemon.status?.connectionSummary == "1 VPN connected")
        let older = try link("up")
        #expect(older.channel == nil && older.label == "Connected")
        _ = try link("down")
        #expect(model.daemon.status?.connectionSummary == "Disconnected")
    }

    @Test func otpOnlyStoresOnlyAcceptedName() async throws {
        vpn.rememberLogin(VPNLogin(user: "previous", password: "unused"))
        vpn.otpOnly = true
        auth.begin(vpn)
        await auth.prepare(try link("waiting", #","prompt_id":1"#), vpn: vpn, model: model)
        model.vpnUser = "alice"
        #expect(!auth.canSubmit(model, vpn: vpn))
        model.vpnCode = "012345"
        let request = try #require(auth.answer(model, vpn: vpn))
        #expect(request.prompt_id == 1)
        #expect(request.login?.password == "012345")
        #expect(request.login?.otp == nil)
        #expect(model.vpnCode.isEmpty)
        #expect(vpn.otpUsername == nil)
        auth.observe(try link("up"))
        #expect(vpn.otpUsername == "alice")
        #expect(vault.logins["demo"]?.password == "unused")
        auth.begin(vpn)
        await auth.prepare(try link("waiting", #","prompt_id":2"#), vpn: vpn, model: model)
        model.vpnCode = "654321"
        #expect(auth.answer(model, vpn: vpn)?.login?.username == "alice")
    }

    @Test func passwordAndSecondFactor() async throws {
        auth.begin(vpn)
        await auth.prepare(try link("waiting", #","prompt_id":1"#), vpn: vpn, model: model)
        model.vpnUser = "user"
        model.vpnPassword = "test"
        let request = try #require(auth.answer(model, vpn: vpn))
        #expect(request.login?.password == "test")
        #expect(model.vpnPassword.isEmpty)
        let next = try link("waiting", #","prompt_id":2,"challenge":"Enter code","code_only":true"#)
        auth.observe(next)
        await auth.prepare(next, vpn: vpn, model: model)
        #expect(auth.prompt?.needsPassword == false)
        #expect(!auth.canSubmit(model, vpn: vpn))
        model.vpnCode = "034521"
        let second = try #require(auth.answer(model, vpn: vpn))
        #expect(second.login?.password == nil)
        #expect(second.login?.otp == "034521")
        #expect(vault.logins.isEmpty)
        auth.observe(try link("up"))
        #expect(vault.logins["demo"] == VPNLogin(user: "user", password: "test"))
    }

    @Test func savedPasswordAndStaticChallenge() async throws {
        vpn.rememberLogin(VPNLogin(user: "user", password: "test"))
        auth.begin(vpn)
        await auth.prepare(try link("waiting", #","prompt_id":3,"challenge":"Code""#), vpn: vpn, model: model)
        #expect(auth.prompt?.needsPassword == false)
        model.vpnCode = "123456"
        let request = try #require(auth.answer(model, vpn: vpn))
        #expect(request.login?.password == "test")
        #expect(request.login?.otp == "123456")
        auth.observe(try link("failed"))
        auth.begin(vpn)
        await auth.prepare(try link("waiting", #","prompt_id":4"#), vpn: vpn, model: model)
        #expect(auth.prompt?.needsPassword == true)
        model.vpnPassword = "wrong"
        _ = auth.answer(model, vpn: vpn)
        auth.observe(try link("down"))
        #expect(vault.logins["demo"]?.password == "test")
    }
}
