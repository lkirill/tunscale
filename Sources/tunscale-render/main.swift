// tunscale-render panels <dir>   every panel state as PNG, light and dark
// tunscale-render iconset <dir>  the app icon in all sizes, for iconutil
import AppKit
import SwiftUI
import TunscaleCore
import TunscaleUI

struct NoLoginItem: LoginItem { let isEnabled = true; func set(_ on: Bool) {} }

struct StubVault: LoginVault {
    func user(_ id: String) -> String? { id == "office" ? "alice" : nil }
    func load(_ id: String) async -> VPNLogin? { nil }
    func save(_ login: VPNLogin?, _ id: String) {}
}

@MainActor func render(_ name: String, profiles: [String] = [], dir: URL, setUp: (PanelModel) async -> Void = { _ in }) async throws {
    let vpns = VPNList { VPNStore(id: $0, vault: StubVault()) }
    vpns.sync(profiles)
    let model = PanelModel(vpns: vpns, loginItem: NoLoginItem()) { _ in }
    model.interfaceNames = { ["100.64.0.1": "utun2"] }
    model.lookupRoute = { ip in ip.hasPrefix("10.42.64.") ? "utun4" : "utun2" }
    model.readNetwork = {
        NetworkSnapshot(dns: """
            resolver #1
            search domain[0] : corp.example.com
            nameserver[0] : 100.100.100.100
            resolver #2
            domain : corp.example.com
            nameserver[0] : 10.99.0.1
            """, table: """
            Destination Gateway Flags Netif
            10.42 link#10 USc utun2
            172.20 link#10 USc utun2
            192.168.10 link#10 USc utun2
            192.168.50 link#10 USc utun2
            10.42.64/18 link#14 USc utun4
            10.99 link#14 USc utun4
            172.31.8/21 link#14 USc utun4
            """, interfaces: ["100.64.0.1": "utun2", "10.99.0.10": "utun4"])
    }
    await setUp(model)
    for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        let view = NSHostingView(rootView: PanelView(model: model).environment(\.controlActiveState, .active).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = view
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: dir.appending(path: "\(name)-\(suffix).png"))
    }
}

let args = Bundle.main.bundleIdentifier == "net.tunscale.material-preview"
    ? ["tunscale-render", "materials", NSTemporaryDirectory()] : CommandLine.arguments
guard args.count == 3 else { print("usage: tunscale-render panels|iconset|materials|material-test|menu-test <dir>"); exit(2) }
let dir = URL(fileURLWithPath: args[2], isDirectory: true)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
if args[1] == "iconset" {
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let file = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
            try TunnelIcon.appIcon(size: size * scale).representation(using: .png, properties: [:])!.write(to: dir.appending(path: file))
        }
    }
} else {
    NSApplication.shared.setActivationPolicy(args[1] == "materials" ? .accessory : .prohibited)
    if args[1] == "panels" {
        try await render("setup", dir: dir)
        let external = try JSONDecoder().decode(RustStatus.self, from: Data("""
        {"api":1,"pid":121,"native":true,"overlaps":[],"profiles":["demo"],"tailscale":{"state":"down"},"openvpn":{"state":"down"}}
        """.utf8))
        try await render("tunscaled-external", profiles: ["demo"], dir: dir) {
            $0.daemon.status = external
            $0.daemon.externalTailscale = .connected
        }
    }
    let rust = try JSONDecoder().decode(RustStatus.self, from: Data("""
        {"api":1,"pid":121,"native":true,"profile_servers":{"demo":{"count":6,"random":true}},"overlaps":[],"tailscale":{"state":"up","address":"100.64.0.1",
         "control_url":"https://hs.example.com","accept_routes":true,"accept_dns":true,
         "routes":["10.42.0.0/16","192.168.10.0/24","172.20.0.0/16","192.168.50.0/24"],
         "peers":[{"id":"1","host":"vps-ams","ip":"100.64.0.4","online":true,"exit":true},
                  {"id":"2","host":"homelab","ip":"100.64.0.3","online":true,"exit":true},
                  {"id":"3","host":"lab-node","dns_name":"lab.example.org","ip":"100.64.0.7","online":false,"handshake":false,"tx":0,"rx":0,"relay":"ams"}]},
         "openvpn":{"state":"up","address":"10.99.0.10","profile":"demo","tx":2013,"rx":1875,"keepalives":13,"drops":0,
         "remote_number":3,"remote_count":6,"server_attempts":[5,1,3],
         "channel":{"state":"receiving","uptime":867,"last_rx":3,"unanswered":0,"renewals":2,"last_renewal":22},
         "routes":["10.42.64.0/18","192.168.10.0/24","10.99.0.0/16","172.31.8.0/21"]}}
        """.utf8))
    if args[1] == "menu-test" {
        do { try await checkMenuPanel(rust) }
        catch { print("FAIL: menu panel", error); exit(1) }
        exit(0)
    }
    if args[1] == "materials" { runComparison(rust) }
    if args[1] == "material-test" {
        try await compareMaterials(rust, smoke: true)
        exit(0)
    }
    let stalled = try JSONDecoder().decode(RustStatus.self, from: Data("""
        {"api":1,"pid":121,"native":true,"profile_servers":{"demo":{"count":6,"random":true}},"overlaps":[],"tailscale":{"state":"up","address":"100.64.0.1"},
         "openvpn":{"state":"up","profile":"demo","address":"10.99.0.10","tx":1194,"rx":501,"keepalives":43,"drops":0,
         "remote_number":1,"remote_count":6,"server_attempts":[1],"send_errors":0,"receive_errors":0,"gateway_check":"answered",
         "ingress":{"frames":558,"last_frame":1,"last_keepalive":1,"last_gateway":52,"data":545,"control":1,"occ":1,"queued":501,"writes":{"packets":501,"errors":0,"last":98},"bad_control":0,"malformed":0,"no_key":0,"open_failed":0,"framing":0,"since_payload":{"frames":20,"bytes":800,"data":20,"control":0,"keepalives":19,"occ":1}},
         "auth_updates":0,"mtu":1400,"outbound":{"packets":1194,"other_source":0,"max_size":1400,"over_mtu":0,"fragments":0,"invalid_length":0,"checksum_mismatch":0},
         "channel":{"state":"stalled","uptime":1630,"last_rx":98,"unanswered":89,"renewals":1,"last_renewal":116}}}
        """.utf8))
    try await render("tunscaled-stalled", profiles: ["demo"], dir: dir) { $0.daemon.status = stalled }
    try await render("tunscaled-stalled-diagnostics", profiles: ["demo"], dir: dir) {
        $0.daemon.status = stalled
        $0.daemon.chooseServer(4, for: "demo")
        $0.daemon.screen = .settings
        $0.page = .diagnostics
    }
    for name in ["login", "otp", "otp-first", "static", "challenge"] {
        let prompt = try JSONDecoder().decode(RustStatus.self, from: Data("""
            {"api":1,"pid":121,"native":true,"overlaps":[],"tailscale":{"state":"down"},
             "openvpn":{"state":"waiting","profile":"demo","prompt_id":42,
             "code_only":\(name == "challenge"),"challenge":\(name == "challenge" || name == "static" ? "\"Enter your verification code\"" : "null")}}
            """.utf8))
        try await render("tunscaled-" + name, profiles: ["demo", "office"], dir: dir) { m in
            m.daemon.status = prompt
            guard let vpn = m.vpns.items.first else { return }
            vpn.otpOnly = name.hasPrefix("otp")
            if name == "otp" { vpn.rememberOTPUsername("alex") }
            await m.daemon.prepareLogin(m, vpn: vpn)
        }
    }
    let screens: [(String, DaemonModel.Screen, PanelModel.Page)] = [
        ("home",.home,.main), ("settings",.settings,.settings), ("diagnostics",.settings,.diagnostics),
        ("devices",.devices,.main), ("exit",.exits,.main), ("profiles",.profiles,.main),
        ("profile",.settings,.vpn("demo")), ("service",.settings,.serviceInfo),
        ("mesh-settings",.settings,.meshSettings), ("profile-settings",.settings,.profilesSettings),
        ("advanced",.settings,.advanced), ("dns",.settings,.dns), ("mesh-status",.settings,.meshStatus),
        ("vpn-status",.settings,.vpnStatus), ("servers",.settings,.servers), ("counters",.settings,.counters),
        ("incoming",.settings,.incoming), ("outbound",.settings,.outbound), ("summary",.settings,.routesSummary),
        ("routes",.settings,.routes), ("overlap",.settings,.routes)
    ]
    for (name, screen, page) in screens {
        try await render("tunscaled-" + name, profiles: name == "profiles" ? ["demo", "office"] : ["demo"], dir: dir) {
            $0.daemon.status = ["incoming","outbound","vpn-status"].contains(name) ? stalled : rust
            $0.daemon.screen = screen
            if name == "devices" { $0.daemon.selectedPeer = "100.64.0.7" }
            $0.page = page
            $0.vpns.items.first?.otpOnly = true
            $0.overlapsOnly = name == "overlap"
            await $0.refreshNetwork()
        }
    }
}
