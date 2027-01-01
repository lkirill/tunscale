import AppKit
import SwiftUI
import TunscaleCore

// A bundle replacement can leave the old menu-bar process running. Its
// identity no longer matches the client authorized by the new service.
struct LaunchExecutable {
    private let path: String?
    private let initial: FileIdentity?

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        init?(_ path: String?) {
            guard let path, let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
            self.device = device.uint64Value
            self.inode = inode.uint64Value
        }
    }

    init(path: String? = Bundle.main.executablePath) {
        self.path = path
        initial = FileIdentity(path)
    }

    var replaced: Bool {
        guard let initial else { return false }
        return FileIdentity(path) != initial
    }
}

@Observable @MainActor
public final class DaemonModel {
    package enum Screen { case home, mesh, devices, exits, settings, profiles }
    package var screen = Screen.home
    var service = DaemonService.State.missing
    var lost = false
    package var externalTailscale = ExternalTailscale.inactive
    @ObservationIgnored var readExternalTailscale: () -> ExternalTailscale = { .current() }
    func refreshExternalTailscale() {
        let next = readExternalTailscale()
        if externalTailscale != next { externalTailscale = next }
    }

    func available(mesh: Bool, active: Bool, hasProfile: Bool) -> Bool {
        active || (mesh ? externalTailscale == .inactive : hasProfile)
    }

    private let executable = LaunchExecutable()
    private(set) var needsRelaunch = false

    @discardableResult
    private func checkReplacement() -> Bool {
        guard executable.replaced else { return false }
        generation += 1
        polling?.cancel()
        polling = nil
        status = nil
        lost = false
        error = nil
        needsRelaunch = true
        return true
    }

    private let defaults: UserDefaults
    private static let connectKey = "tunscaled.tailscale.connectOnLaunch"
    var connectOnLaunch: Bool {
        didSet { defaults.set(connectOnLaunch, forKey: Self.connectKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        connectOnLaunch = defaults.bool(forKey: Self.connectKey)
    }

    public func bootstrap(_ model: PanelModel) async {
        await retry(model, waitForService: true)
        if let request = launchRequest(conflictingVPN: externalTailscale != .inactive) {
            await perform(request)
        }
    }

    // Only applicationDidFinishLaunching calls bootstrap. Polls, repairs and
    // opening the popover must respect a manual disconnect.
    func launchRequest(conflictingVPN: Bool) -> RustRequest? {
        guard connectOnLaunch, !conflictingVPN, let link = status?.tailscale,
              link.state == "down" || link.state == "failed",
              ControlServer.validated(server) != nil else { return nil }
        return quickConnectRequest()
    }

    // A restart by launchd can leave the socket unavailable for several seconds.
    // Retry status only. Never replay a login, connection, or installer request.
    static func waitForStatus(wait: Bool, delay: Duration = .milliseconds(250),
                              read: () async throws -> RustStatus) async -> RustStatus? {
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            guard !Task.isCancelled else { return nil }
            if let next = try? await read() { return next }
            guard wait else { return nil }
            do { try await Task.sleep(for: delay) } catch { return nil }
        } while ContinuousClock.now < deadline
        return nil
    }

    private func attach(wait: Bool) async -> RustStatus? {
        await Self.waitForStatus(wait: wait) { try await client.attach() }
    }

    private func waitInBackground(_ model: PanelModel) {
        polling?.cancel()
        error = nil
        polling = Task { [weak self, weak model] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, let model, status == nil, !checkReplacement() else { return }
                guard !busy else { continue }
                let current = generation
                if let next = await attach(wait: false), !Task.isCancelled, !busy,
                   generation == current, status == nil {
                    start(model, prepared: next)
                    return
                }
            }
        }
    }

    func recover() {
        guard lost, !busy else { return }
        generation += 1
        polling?.cancel(); polling = nil
        status = nil
        clear()
        screen = .home
    }

    func retry(_ model: PanelModel, waitForService: Bool = false) async {
        guard !busy, status == nil, !checkReplacement() else { return }
        busy = true
        polling?.cancel(); polling = nil
        service = await DaemonService.state()
        let current = await attach(wait: waitForService && service == .installed)
        busy = false
        guard !checkReplacement() else { return }
        if let current { start(model, prepared: current) }
        else if service == .installed { waitInBackground(model) }
    }

    func manage(_ model: PanelModel, install: Bool) async {
        guard !busy, status?.tailscale.active != true, status?.openvpn.active != true, !checkReplacement() else { return }
        busy = true
        error = nil
        generation += 1
        do {
            try await DaemonService.change(install: install)
            polling?.cancel(); polling = nil
            status = nil
            lost = false
            service = await DaemonService.state()
            if install && service == .installed {
                if let next = await attach(wait: true) {
                    busy = false
                    start(model, prepared: next)
                    return
                }
                waitInBackground(model)
            }
        } catch SetupError.cancelled {} catch {
            service = await DaemonService.state()
            self.error = error.localizedDescription
        }
        busy = false
        model.showPanel()
    }
    var misrouted = false
    var routeInfo: String?
    package var selectedPeer: String?
    package var status: RustStatus?
    var busy = false
    var error: String?
    private let serverKey = "tunscaled.controlServer"
    private let profileKey = "tunscaled.profile"
    var server = ""
    var serverDraft = ""
    var loginOrigin = Screen.home
    var key = ""
    var profile = ""
    // Temporary per-profile overrides for troubleshooting. Never rewrite a saved profile.
    private var serverChoices: [String: Int] = [:]
    func chosenServer(for id: String) -> Int? {
        guard let number = serverChoices[id], let count = status?.profile_servers?[id]?.count,
              number > 0, number <= count else { return nil }
        return number
    }

    package func chooseServer(_ number: Int?, for id: String) {
        serverChoices[id] = number
    }

    let auth = DaemonLogin()
    var dns = false
    var routes = false
    private let client = RustClient()
    private var polling: Task<Void, Never>?
    private var generation = 0

    public var icon: IconState {
        guard let status else { return .noDaemon }
        if lost || error != nil || status.openvpn.stalled || status.tailscale.error != nil || status.tailscale.exitUnavailable || [status.tailscale, status.openvpn].contains(where: { ["needs_login", "failed", "waiting"].contains($0.state) }) { return .attention }
        if status.tailscale.active_exit_id != nil { return .exitNode }
        return status.tailscale.active || status.openvpn.active ? .connected : .off
    }

    func clear() { key = "" }

    private weak var profiles: VPNList?

    private func start(_ model: PanelModel, prepared: RustStatus) {
        refreshExternalTailscale()
        error = nil
        profiles = model.vpns
        server = prepared.tailscale.controlServer ?? ControlServer.preferred(
            saved: defaults.string(forKey: serverKey) ?? defaults.string(forKey: "experimental.controlServer"),
            fallback: defaults.string(forKey: "controlServer") ?? "")
        routes = prepared.tailscale.accept_routes ?? defaults.bool(forKey: "tunscaled.routes")
        dns = prepared.tailscale.accept_dns ?? defaults.bool(forKey: "tunscaled.dns")
        profile = ""
        update(prepared)
        model.page = .main
        screen = .home
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                let connecting = self?.status?.openvpn.state == "connecting"
                do { try await Task.sleep(for: .milliseconds(connecting ? 200 : 2000)) } catch { return }
                await self?.poll()
            }
        }
    }

    func changeProfile(_ request: RustRequest) async throws {
        guard !busy, !lost, status != nil else { throw SetupError.failed("Service unavailable.") }
        busy = true
        defer { busy = false }
        generation += 1
        error = nil
        update(try await client.send(request))
    }

    func select(_ item: VPNStore?) {
        profile = item?.id ?? ""
        clear()
    }

    private func poll() async {
        guard !busy, status != nil, !checkReplacement() else { return }
        if status?.tailscale.active != true { refreshExternalTailscale() }
        let current = generation
        do {
            let next = try await client.send(RustRequest("status"))
            if current == generation { update(next) }
        } catch {
            if current == generation { lost = true }
        }
    }

    private func update(_ next: RustStatus) {
        if let old = status, old.pid != next.pid && (old.tailscale.active || old.openvpn.active) {
            auth.reset()
            error = "tunscaled restarted. Check your VPN connections."
            screen = .home
            clear()
        }
        if let ids = next.profiles, let profiles {
            profiles.sync(ids)
            if !ids.contains(profile) || next.openvpn.active && next.openvpn.profile != profile {
                let choice = next.openvpn.preferredProfile(installed: ids, saved: defaults.string(forKey: profileKey), fallback: nil)
                select(profiles.items.first { $0.id == choice })
            }
        }
        auth.observe(next.openvpn)
        status = next
        lost = false
        let link = next.tailscale
        if let control = link.controlServer, link.active {
            server = control
            if link.state == "up", link.address != nil, defaults.string(forKey: serverKey) != control {
                defaults.set(control, forKey: serverKey)
            }
        }
        if link.state == "up" {
            if let value = link.accept_dns, dns != value { dns = value }
            if let value = link.accept_routes, routes != value { routes = value }
            saveSettings()
        }
        if next.openvpn.state == "up", let id = next.openvpn.profile, defaults.string(forKey: profileKey) != id {
            defaults.set(id, forKey: profileKey)
        }
    }

    func saveSettings() {
        if defaults.object(forKey: "tunscaled.dns") as? Bool != dns { defaults.set(dns, forKey: "tunscaled.dns") }
        if defaults.object(forKey: "tunscaled.routes") as? Bool != routes { defaults.set(routes, forKey: "tunscaled.routes") }
    }

    func configure(_ change: RustRequest.Change) async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        generation += 1
        error = nil
        do {
            let next = try await client.send(RustRequest(change: change))
            update(next)
            if case .exitNode = change { screen = .home }
        } catch { self.error = error.localizedDescription }
    }

    func perform(_ request: RustRequest) async {
        guard !busy else { return }
        if request.startsTailscale {
            refreshExternalTailscale()
            guard externalTailscale == .inactive else { return }
        }
        generation += 1
        busy = true; defer { busy = false }
        error = nil
        do {
            let next = try await client.send(request)
            clear()
            update(next)
            screen = .home
        } catch { self.error = error.localizedDescription }
    }

    func editServer() {
        clear()
        serverDraft = server
        loginOrigin = screen
        screen = .mesh
    }

    func quickConnectRequest() -> RustRequest? {
        guard !busy, !lost, status?.tailscale.active != true else { return nil }
        guard let url = ControlServer.validated(server) else {
            editServer()
            return nil
        }
        var login = RustRequest.Login()
        login.control = url
        login.dns = dns
        login.routes = routes
        return RustRequest("up", vpn: "tailscale", login: login)
    }

    func connectMesh() async {
        guard !busy, let url = ControlServer.validated(screen == .mesh ? serverDraft : server) else {
            error = "Enter an HTTPS control server."
            return
        }
        var login = RustRequest.Login()
        server = url
        login.control = url; login.dns = dns; login.routes = routes
        login.auth_key = key.isEmpty ? nil : key
        clear()
        await perform(RustRequest("up", vpn: "tailscale", login: login))
    }
}

struct DaemonSetupPanel: View {
    let model: PanelModel
    let rust: DaemonModel

    var body: some View {
        HStack {
            Text("Tunscale").font(.headline)
            Spacer()
            Text("tunscaled").foregroundStyle(.secondary)
        }.padding(.horizontal, 8)
        Divider()
        VStack(alignment: .leading, spacing: 10) {
            if rust.needsRelaunch {
                Text("Reopen Tunscale").font(.headline)
                Text("Tunscale was replaced while running. Quit and open it again to use the new version. Your VPNs will stay connected.")
                    .foregroundStyle(.secondary)
            } else {
                switch rust.service {
                case .approval:
                    Text("Allow Tunscale in Login Items & Extensions, then return here.")
                    Button("Open System Settings…") { DaemonService.openApproval() }
                case .conflict:
                    Text("Remove the local service before enabling this signed version.")
                    Button("Remove local service…") { Task { await rust.manage(model, install: false) } }
                case .installed:
                    Text("Connecting to tunscaled…").font(.headline)
                    Text("Tunscale will reconnect when the service is ready.").foregroundStyle(.secondary)
                default:
                    Text(rust.service == .missing ? "Install the VPN service" : "Update or repair the VPN service").font(.headline)
                    Text("Administrator approval is needed for setup and some updates. The service runs in the background after you quit Tunscale.")
                        .foregroundStyle(.secondary)
                    Button(rust.service == .missing ? "Install tunscaled…" : "Update or repair…") {
                        Task { await rust.manage(model, install: true) }
                    }.buttonStyle(.borderedProminent)
                }
                if rust.service == .update || rust.service == .installed {
                    Text("Repairing or removing the service interrupts any VPNs it is running.")
                        .foregroundStyle(.secondary).font(.caption)
                    if rust.service == .installed {
                        Button("Repair service…") { Task { await rust.manage(model, install: true) } }
                    }
                    Button("Remove service…") { Task { await rust.manage(model, install: false) } }
                }
                if rust.service != .missing {
                    Button("Retry") { Task { await rust.retry(model) } }
                }
            }
            if let message = rust.error { ErrorBar(text: message) { rust.error = nil } }
            Divider()
            HStack {
                Spacer()
                Button("Quit") { model.quit() }
            }
        }.fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8).disabled(rust.busy)
    }
}

struct DaemonPanel: View {
    @Bindable var model: PanelModel
    @Bindable var rust: DaemonModel
    let status: RustStatus

    var body: some View {
        Group {
            switch rust.screen {
            case .home: home
            case .devices: devices
            case .profiles: ProfilesPage(model: model)
            case .exits: exits
            case .settings:
                switch model.page {
                case .diagnostics, .meshStatus, .vpnStatus, .dns, .routesSummary, .servers, .counters, .incoming, .outbound:
                    DiagnosticsPage(model: model)
                case .meshSettings: meshSettings
                case .profilesSettings: profilesSettings
                case .advanced:
                    PageTitle(title: "Advanced", backTitle: "Settings") { model.page = .settings }
                    Divider()
                    LinkRow(title: "VPN service", detail: "tunscaled", symbol: "gearshape") { model.page = .serviceInfo }
                case .routes: RoutesPage(model: model)
                case .route(let id): RouteDetails(model: model, id: id)
                case .serviceInfo: serviceInfo
                case .vpn(let id): VPNPage(model: model, id: id)
                default: settings
                }
            case .mesh: meshLogin
            }
        }.disabled(rust.busy || rust.lost)
        if let message = rust.error { ErrorBar(text: message) { rust.error = nil } }
        if rust.lost {
            Text("Reconnecting to tunscaled…").foregroundStyle(.orange)
            Button("Service settings") { rust.recover() }
        }
    }

    private func row(_ mesh: Bool) -> some View {
        let link = mesh ? status.tailscale : status.openvpn
        let external = mesh && !link.active && rust.externalTailscale != .inactive
        return ConnectionRow(model: model, title: mesh ? "Tailscale" : "OpenVPN",
            logo: mesh ? .tailscale : .openVPN, status: external ? rust.externalTailscale.label : (mesh ? link.label : vpnLabel),
            address: link.address ?? "", available: rust.available(mesh: mesh, active: link.active, hasProfile: !model.vpns.items.isEmpty),
            isOn: Binding(get: { link.active }, set: { on in
                if !mesh, let vpn = currentVPN {
                    Task { await rust.setOpenVPN(model, vpn: vpn, on: on) }
                } else if !on {
                    Task { await rust.perform(RustRequest("down", vpn: mesh ? "tailscale" : "openvpn")) }
                } else if mesh {
                    Task {
                        guard let request = rust.quickConnectRequest() else { return }
                        await rust.perform(request)
                    }
                }
            }))
    }

    @ViewBuilder private var home: some View {
        HStack {
            Text("Tunscale").font(.system(size: 14, weight: .semibold))
            Spacer()
            Button { model.page = .settings; rust.screen = .settings } label: {
                Label("Settings", systemImage: "gearshape").labelStyle(.iconOnly).font(.system(size: 16))
            }.buttonStyle(.plain).help("Settings")
        }.padding(.horizontal, 8).frame(height: 30)
        Divider()
        VStack(spacing: 0) {
            row(true)
            if !status.tailscale.active && rust.externalTailscale != .inactive {
                VStack(alignment: .leading, spacing: 5) {
                    Text(rust.externalTailscale == .unknown
                         ? "Check the Tailscale app before connecting here. OpenVPN is available separately."
                         : "Disconnect in the Tailscale app to use this switch. OpenVPN is available separately.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Open Tailscale") { ExternalTailscale.openClient() }
                        Button("Check again") { rust.refreshExternalTailscale() }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.bottom, 6)
            } else {
                HStack(spacing: 6) {
                    let up = status.tailscale.state == "up"
                    let count = (status.tailscale.peers ?? []).filter { $0.online == true }.count
                    TailscaleShortcut(title: "Exit Node", detail: up || status.tailscale.exit_id != nil ? exitTitle : "Off") {
                        rust.screen = .exits
                    }.disabled(!up && status.tailscale.exit_id == nil)
                    TailscaleShortcut(title: "Devices", detail: up ? "\(count) online" : "Offline") {
                        model.query = ""
                        rust.selectedPeer = nil
                        rust.screen = .devices
                    }.disabled(!up)
                }.padding(.horizontal, 6).padding(.vertical, 3)
            }
            if status.tailscale.exitUnavailable {
                Text("Exit node unavailable. Choose another node or None to restore internet access.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
            }
        }
        if let login = status.tailscale.auth_url {
            ValueLine(title: "Control server", value: rust.server)
            if let url = ControlServer.browserURL(login, server: rust.server) {
                Button("Sign in at " + (url.host ?? "server") + "…") { NSWorkspace.shared.open(url) }
                    .padding(.horizontal, 8)
            } else {
                Text("Unexpected sign-in address. Disconnect and check the control server.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
            }
        }
        if let msg = status.tailscale.error { Text(msg).foregroundStyle(.red).padding(.horizontal, 8) }
        Divider()
        VStack(spacing: 0) {
            row(false)
            DashboardLink(title: "Profile", detail: currentVPN?.id ?? "Add…") {
                if model.vpns.items.isEmpty { model.page = .profilesSettings; rust.screen = .settings }
                else { rust.screen = .profiles }
            }
        }
        if status.openvpn.stalled, let channel = status.openvpn.channel {
            VStack(alignment: .leading, spacing: 5) {
                Label("Traffic sent without replies for \(channel.unanswered) s.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Diagnostics") {
                        model.snapshot = nil
                        model.page = .diagnostics
                        rust.screen = .settings
                    }
                    Spacer()
                    if let vpn = model.vpns.items.first(where: { $0.id == status.openvpn.profile }) {
                        Button("Reconnect") {
                            Task {
                                guard let current = rust.status?.openvpn, current.stalled,
                                      current.profile == vpn.id else { return }
                                await rust.setOpenVPN(model, vpn: vpn, on: true)
                            }
                        }.help("Restart only OpenVPN. A new code may be required.")
                    }
                }
            }.padding(.horizontal, 8)
        }
        if status.openvpn.dns_skipped == true {
            Label("Using system DNS. The VPN supplied no domains.", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
        }
        if let msg = status.openvpn.error {
            Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).padding(.horizontal, 8)
        }
        if let vpn = currentVPN, let id = status.openvpn.prompt_id {
            Group {
                if let prompt = rust.auth.prompt, rust.auth.promptID == id {
                    VPNAuthForm(model: model, vpn: vpn, prompt: prompt, canSubmit: rust.auth.canSubmit(model, vpn: vpn),
                        cancel: { Task { await rust.setOpenVPN(model, vpn: vpn, on: false) } },
                        send: { Task { await rust.auth.submit(model, vpn: vpn) } })
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }.task(id: id) { await rust.prepareLogin(model, vpn: vpn) }
        }
        footer
    }

    private var profileName: String {
        status.openvpn.active ? status.openvpn.profile ?? rust.profile : rust.profile
    }

    private var currentVPN: VPNStore? {
        model.vpns.items.first { $0.id == profileName } ?? model.vpns.items.first
    }

    private var vpnLabel: String {
        guard status.openvpn.prompt_id != nil else { return status.openvpn.label }
        let otp = rust.auth.prompt?.allowsOTPOnly == true && currentVPN?.otpOnly == true && currentVPN?.otpUsername != nil
        return status.openvpn.code_only == true || rust.auth.prompt?.needsPassword == false || otp
            ? "Waiting for your code" : "Waiting for your login"
    }

    private var exitTitle: String {
        guard status.tailscale.exit_id != nil else { return "None" }
        return status.tailscale.selectedExit?.name ?? "Unavailable"
    }

    private func exitOption(_ peer: RustStatus.Peer?) -> some View {
        let selected = status.tailscale.exit_id == peer?.id
        let available = peer == nil || (peer?.selectable == true && status.tailscale.state == "up")
        return Button {
            Task { await rust.configure(.exitNode(peer?.id)) }
        } label: {
            PanelLine(title: peer?.name ?? "None", symbol: peer == nil ? "minus.circle" : "globe",
                      color: selected ? Palette.link : .secondary) {
                if !available { Text(peer?.expired == true ? "Expired" : "Offline").foregroundStyle(.secondary) }
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Palette.link) }
            }
            .background(Color.accentColor.opacity(selected ? 0.075 : 0), in: .rect(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(!available)
            .help(peer?.ip ?? "Use your usual internet connection")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var exits: some View {
        PageTitle(title: "Exit Node") { rust.screen = .home }
        Divider()
        let link = status.tailscale
        VStack(spacing: 0) {
            exitOption(nil)
            ForEach(link.exitNodes, id: \.id) { peer in exitOption(peer) }
        }
        if link.exitUnavailable {
            Text("Selected exit node unavailable. Choose None to stop using it.").foregroundStyle(.orange)
        } else if link.exitNodes.isEmpty {
            Text("No devices are offering an exit node.").foregroundStyle(.secondary)
        }
        Divider()
        ToggleRow(title: "Allow LAN access", isOn: link.allow_lan == true) { on in
            Task { await rust.configure(.allowLAN(on)) }
        }.disabled(link.state != "up")
        Text("Switching exit nodes may interrupt open connections.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
    }

    @ViewBuilder private var settings: some View {
        PageTitle(title: "Settings") { model.page = .main; rust.screen = .home }
        Divider()
        ToggleRow(title: "Launch at login", isOn: model.launchAtLogin) { model.setLaunchAtLogin($0) }
        Divider()
        VStack(spacing: 0) {
            LinkRow(title: "Tailscale", logo: .tailscale) { model.page = .meshSettings }
            let count = model.vpns.items.count
            LinkRow(title: "OpenVPN", detail: count == 1 ? "1 profile" : "\(count) profiles", logo: .openVPN) {
                model.page = .profilesSettings
            }
        }
        Divider()
        VStack(spacing: 0) {
            LinkRow(title: "Diagnostics", detail: status.openvpn.stalled ? "No replies" : "", symbol: "waveform.path.ecg") {
                model.snapshot = nil
                model.page = .diagnostics
            }
            LinkRow(title: "Advanced", symbol: "gearshape") { model.page = .advanced }
        }
        footer
    }

    @ViewBuilder private var meshSettings: some View {
        PageTitle(title: "Tailscale", backTitle: "Settings") { model.page = .settings }
        Divider()
        let link = status.tailscale
        let connected = link.state == "up"
        VStack(spacing: 4) {
            ToggleRow(title: "Connect Tailscale on launch", isOn: rust.connectOnLaunch) { rust.connectOnLaunch = $0 }
                .help("Connect Tailscale when Tunscale starts. Enable Launch at login to connect when you sign in to your Mac.")
            Divider()
            ToggleRow(title: "Accept DNS", isOn: connected ? link.accept_dns == true : rust.dns) { on in
                if connected { Task { await rust.configure(.dns(on)) } } else { rust.dns = on; rust.saveSettings() }
            }
            ToggleRow(title: "Accept routes", isOn: connected ? link.accept_routes == true : rust.routes) { on in
                if connected { Task { await rust.configure(.routes(on)) } } else { rust.routes = on; rust.saveSettings() }
            }
            Divider()
            let host = URL(string: link.controlServer ?? rust.server)?.host ?? rust.server
            if link.active {
                ValueLine(title: "Control server", value: host)
            } else {
                LinkRow(title: "Control server", detail: host.isEmpty ? "Set up" : host) { rust.editServer() }
            }
        }.disabled(link.active && !connected)
    }

    @ViewBuilder private var profilesSettings: some View {
        PageTitle(title: "OpenVPN", backTitle: "Settings") { model.page = .settings }
        PanelSection(title: "Profiles") {
            ForEach(model.vpns.items) { item in
                LinkRow(title: item.id, detail: status.openvpn.profile == item.id && status.openvpn.active ? status.openvpn.label : (item.otpOnly ? "OTP only" : "")) {
                    model.page = .vpn(item.id)
                }
            }
            PanelAction(title: "Add profile…", symbol: "plus.circle") {
                Task { await model.addVPN() }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        Divider()
        let connected = status.tailscale.state == "up" || status.openvpn.state == "up"
        let active = status.tailscale.active || status.openvpn.active
        HStack(spacing: 4) {
            Circle().fill(status.openvpn.stalled ? Color.orange : connected ? Palette.online : Color.secondary)
                .frame(width: 7, height: 7).accessibilityHidden(true)
            Text(!active && rust.externalTailscale == .connected ? "Tunscale disconnected" : status.connectionSummary).font(.system(size: 12)).lineLimit(1).padding(.leading, 2)
            Spacer(minLength: 0)
            Button {
                Task { await rust.perform(RustRequest("disconnect")) }
            } label: {
                Image(systemName: "stop.circle").frame(width: 28, height: 26).contentShape(.rect)
            }.disabled(!active).accessibilityLabel("Disconnect all").help("Disconnect all VPNs")
            Divider().frame(height: 14)
            Button { model.quit() } label: {
                Image(systemName: "rectangle.portrait.and.arrow.right").frame(width: 28, height: 26).contentShape(.rect)
            }.accessibilityLabel("Quit Tunscale").help("Quit Tunscale and leave VPNs connected")
        }.font(.system(size: 15)).foregroundStyle(.secondary).buttonStyle(.plain)
            .padding(.leading, 8).padding(.trailing, 2)
    }

    @ViewBuilder private var serviceInfo: some View {
        PageTitle(title: "VPN service", backTitle: "Advanced") { model.page = .advanced }
        PanelSection(title: "Service status") {
            ValueLine(title: "tunscaled", value: "PID \(status.pid)")
            ValueLine(title: "Control API", value: "v\(status.api)")
        }
        Divider()
        PanelAction(title: "Remove tunscaled…", symbol: "trash", destructive: true) {
            Task { await rust.manage(model, install: false) }
        }.disabled(status.tailscale.active || status.openvpn.active)
        Text("Disconnect both VPNs before removing the service. Saved profiles are kept.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
    }

    private var meshLogin: some View {
        VStack(alignment: .leading, spacing: 8) {
            PageTitle(title: "Tailscale") { rust.clear(); rust.screen = rust.loginOrigin }
            Divider()
            Text("Control server").font(.caption)
            TextField("https://…", text: $rust.serverDraft)
            SecureField("Auth key (optional)", text: $rust.key)
            Text("Leave blank for browser login or to reuse this device.").font(.caption).foregroundStyle(.secondary)
            Toggle("Accept routes", isOn: $rust.routes)
            Toggle("Accept DNS", isOn: $rust.dns)
            Button("Connect") { Task { await rust.connectMesh() } }
                .buttonStyle(.borderedProminent)
                .disabled(rust.externalTailscale != .inactive || ControlServer.validated(rust.serverDraft) == nil)
        }.padding(.horizontal, 6)
    }

    @ViewBuilder private var devices: some View {
        PageTitle(title: "Devices") { rust.screen = .home }
        Divider()
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find devices by name or IP", text: $model.query).textFieldStyle(.plain)
            if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }.padding(7).background(.secondary.opacity(0.09), in: .rect(cornerRadius: 9)).padding(.horizontal, 5)
        let peers = (status.tailscale.peers ?? []).filter {
            $0.matches(model.query)
        }.sorted { a, b in
            if (a.online == true) != (b.online == true) { return a.online == true }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        VStack(spacing: 0) {
            if peers.isEmpty { Text(model.query.isEmpty ? "No devices available" : "No matches").foregroundStyle(.secondary).padding() }
            ForEach(peers, id: \.ip) { peer in
                deviceRow(peer)
            }
        }
    }

    private func deviceRow(_ peer: RustStatus.Peer) -> some View {
        let expanded = rust.selectedPeer == peer.ip
        let copied = model.copied == peer.ip
        return VStack(spacing: 0) {
            HStack(spacing: 5) {
                Button {
                    rust.misrouted = false
                    rust.routeInfo = nil
                    rust.selectedPeer = expanded ? nil : peer.ip
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption2).frame(width: 13)
                        Circle().fill(peer.online == true ? Palette.online : .secondary).frame(width: 6, height: 6)
                        Text(peer.name).fontWeight(expanded ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }.frame(height: 30).contentShape(.rect)
                }.help("Connection details")
                Button { model.copyText(peer.ip) } label: {
                    Text(copied ? "✓ Copied" : peer.ip).font(.system(size: 12))
                        .monospacedDigit().foregroundStyle(copied ? Palette.link : Color.secondary)
                        .fixedSize().frame(minWidth: 80, minHeight: 30, alignment: .trailing).contentShape(.rect)
                }.help("Copy IP address").accessibilityLabel("Copy IP address \(peer.ip)")
            }.buttonStyle(.plain).padding(.horizontal, 7)
            if expanded {
                peerDetails(peer)
            }
        }.background(Color.secondary.opacity(expanded ? 0.09 : 0), in: .rect(cornerRadius: 9))
    }

    private func peerValue(_ title: String, _ value: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
                .foregroundStyle(warning ? Color.orange : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }.frame(minHeight: 20)
    }

    private func peerDetails(_ peer: RustStatus.Peer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().padding(.bottom, 5)
            if !peer.host.isEmpty && peer.host != peer.name { peerValue("Hostname", peer.host) }
            peerValue("Interface", rust.routeInfo ?? "Checking…", warning: rust.misrouted)
            if peer.direct == true { peerValue("Path", "Direct UDP") }
            else if peer.peer_relay == true { peerValue("Path", "Peer relay") }
            else if status.tailscale.live_derps == 0 { peerValue("Path", "Unavailable", warning: true) }
            else if let region = peer.relay { peerValue("DERP region", region) }
            if let tx = peer.tx { peerValue("Sent", "\(tx.formatted()) B") }
            if let rx = peer.rx { peerValue("Received", "\(rx.formatted()) B") }
            if peer.expired == true { peerValue("Device key", "Expired", warning: true) }
            else if let handshake = peer.handshake { peerValue("Handshake", handshake ? "Recorded" : "Never") }
            Button { model.copyText(peer.ip) } label: {
                Label(model.copied == peer.ip ? "Copied" : "Copy IP", systemImage: model.copied == peer.ip ? "checkmark" : "doc.on.doc")
            }.buttonStyle(.plain).foregroundStyle(Palette.link).padding(.vertical, 6)
        }.font(.system(size: 11.5)).padding(.leading, 38).padding(.trailing, 9).padding(.bottom, 3)
        .task(id: [peer.ip, status.tailscale.address ?? ""]) {
            while !Task.isCancelled {
                let interfaces = model.interfaceNames()
                let expected = status.tailscale.address.flatMap { interfaces[$0] }
                let actual = await model.lookupRoute(peer.ip)
                guard !Task.isCancelled else { return }
                rust.misrouted = expected == nil || actual != expected
                if let expected {
                    rust.routeInfo = actual == expected ? expected :
                        "\(actual ?? "Unknown") · expected \(expected)"
                } else { rust.routeInfo = "Tailscale unavailable" }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
