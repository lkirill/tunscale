import SwiftUI
import TunscaleCore

enum Palette {
    static let link = Color.accentColor
    static let online = Color(red: 0.12, green: 0.72, blue: 0.47)
}

struct Tile: View {
    let symbol: String
    var color: Color = .secondary

    var body: some View {
        Image(systemName: symbol).font(.system(size: 13, weight: .medium))
            .foregroundStyle(color).frame(width: 17, height: 17)
            .accessibilityHidden(true)
    }
}

struct DiagnosticsPage: View {
    let model: PanelModel

    private var title: String {
        switch model.page {
        case .vpnStatus: "OpenVPN"
        case .meshStatus: "Tailscale"
        case .dns: "DNS"
        case .routesSummary: "Routes"
        case .servers: "Server"
        case .counters: "Packet counters"
        case .incoming: "Incoming traffic"
        case .outbound: "Outgoing IPv4"
        default: "Diagnostics"
        }
    }

    var body: some View {
        let nested = [.servers, .counters, .incoming, .outbound].contains(model.page)
        let root = model.page == .diagnostics
        ZStack(alignment: .topTrailing) {
            PageTitle(title: title, backTitle: root ? "Settings" : nested ? "OpenVPN" : "Diagnostics") {
                model.page = root ? .settings : nested ? .vpnStatus : .diagnostics
            }
            if root || model.page == .dns || model.page == .routesSummary {
                Button { Task { await model.refreshNetwork() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).padding(7).accessibilityLabel("Refresh diagnostics")
            }
        }
        if let status = model.daemon.status {
            let vpn = status.openvpn
            let profile = (vpn.active ? vpn.profile : nil) ?? (model.daemon.profile.isEmpty ? vpn.profile : model.daemon.profile)
            switch model.page {
            case .diagnostics:
                PanelSection(title: "Connections") {
                    let name = profile.map { "OpenVPN · " + $0 } ?? "OpenVPN"
                    LinkRow(title: name, detail: vpn.stalled ? "No replies" : vpn.channel?.label ?? vpn.label,
                            logo: .openVPN, indicator: vpn.stalled ? .orange : vpn.state == "up" ? Palette.online : .secondary) {
                        model.page = .vpnStatus
                    }
                    if vpn.stalled, let age = vpn.channel?.last_rx {
                        Text("No incoming data for " + elapsed(age)).font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                    }
                    LinkRow(title: "Tailscale", detail: status.tailscale.label, logo: .tailscale,
                            indicator: status.tailscale.state == "up" ? Palette.online : .secondary) {
                        model.page = .meshStatus
                    }
                }
                HStack(spacing: 6) {
                    let dns = model.snapshot.map { $0.resolvers.count == 1 ? "1 resolver" : "\($0.resolvers.count) resolvers" }
                    TailscaleShortcut(title: "DNS", detail: dns ?? "Checking…") { model.page = .dns }
                    TailscaleShortcut(title: "Routes", detail: model.report.map { "\($0.routes.count) IPv4" } ?? "Checking…") {
                        model.page = .routesSummary
                    }
                }.padding(.horizontal, 6)
            case .meshStatus:
                Divider()
                detail("Status", status.tailscale.label)
                let link = status.tailscale
                detail("Accept routes", (link.accept_routes ?? model.daemon.routes) ? "On" : "Off")
                detail("Exit node", link.selectedExit?.name ?? (link.exit_id == nil ? "None" : "Unavailable"))
                if let domain = link.magic_dns { detail("MagicDNS", link.accept_dns == true ? domain : "Off") }
                if let count = link.live_derps { detail("DERP connections", String(count)) }
            case .vpnStatus:
                PanelSection(title: profile ?? "Connection") {
                    detail("Data channel", vpn.channel?.label ?? vpn.label)
                    if let channel = vpn.channel {
                        if vpn.gateway_check == "answered", vpn.stalled, let age = vpn.ingress?.last_gateway {
                            detail("Gateway replied", elapsed(age) + " ago")
                        } else if let result = vpn.gatewayResult { detail("Gateway check", result) }
                        detail("Connected for", elapsed(channel.uptime))
                        detail("Packets sent / received", "\(vpn.tx ?? 0) / \(vpn.rx ?? 0)")
                        detail("Last data received", channel.last_rx.map { elapsed($0) + " ago" } ?? "Never")
                        if vpn.stalled { detail("Without replies", elapsed(channel.unanswered)) }
                    }
                    if let profile, let servers = status.profile_servers?[profile], servers.count > 1 {
                        LinkRow(title: "Server", detail: vpn.profile == profile ? vpn.serverPosition ?? "Automatic" : "Automatic") {
                            model.page = .servers
                        }
                    } else if let position = vpn.serverPosition { detail("Server", position) }
                }
                if vpn.channel != nil {
                    Divider()
                    if let path = vpn.ingress {
                        LinkRow(title: "Incoming traffic", detail: vpn.stalled ? path.since_payload?.summary ?? "" : "") {
                            model.page = .incoming
                        }
                    }
                    LinkRow(title: "Packet counters") { model.page = .counters }
                    if vpn.outbound != nil && vpn.mtu != nil {
                        LinkRow(title: "Outgoing IPv4") { model.page = .outbound }
                    }
                }
            case .servers: serverSettings
            case .counters:
                Divider()
                if let channel = vpn.channel {
                    detail("Keepalives received", String(vpn.keepalives ?? 0))
                    if let sent = vpn.send_errors, let received = vpn.receive_errors {
                        detail("Send / receive errors", "\(sent) / \(received)")
                    }
                    detail("Rejected data packets", String(vpn.drops ?? 0))
                    detail("Key renewals", String(channel.renewals))
                    if let age = channel.last_renewal { detail("Last renewal", elapsed(age) + " ago") }
                    if let updates = vpn.auth_updates {
                        detail("Auth updates", String(updates))
                    }
                } else { Text(vpn.label) }
            case .incoming:
                if let path = vpn.ingress {
                    if vpn.stalled, let delta = path.since_payload {
                        PanelSection(title: "Since last IP packet") {
                            detail("Socket frames / bytes", "\(delta.frames) / \(delta.bytes)")
                            detail("Control / data frames", "\(delta.control) / \(delta.data)")
                            detail("Keepalives / OCC", "\(delta.keepalives) / \(delta.occ)")
                        }
                    }
                    PanelSection(title: "Session") {
                        detail("Last socket frame", path.last_frame.map { elapsed($0) + " ago" } ?? "Never")
                        detail("Last keepalive", path.last_keepalive.map { elapsed($0) + " ago" } ?? "Never")
                        detail("IP packets queued", String(path.queued))
                        if let writes = path.writes {
                            detail("Tunnel writes / errors", "\(writes.packets) / \(writes.errors)")
                            detail("Last tunnel write", writes.last.map { elapsed($0) + " ago" } ?? "Never")
                        }
                        DisclosureGroup("Frame counters") {
                            detail("Socket incl. login", String(path.frames))
                            detail("Control / data", "\(path.control) / \(path.data)")
                            detail("OCC messages", String(path.occ))
                            detail("Invalid control", String(path.bad_control))
                            detail("Malformed or empty", String(path.malformed))
                            detail("Missing key", String(path.no_key))
                            detail("Rejected by decoder", String(path.open_failed))
                            detail("Invalid framing", String(path.framing))
                        }.padding(.horizontal, 8)
                    }
                } else { Text("No traffic statistics available.") }
            case .outbound:
                Divider()
                if let ip = vpn.outbound, let mtu = vpn.mtu {
                    detail("Packets inspected", String(ip.packets))
                    detail("Other source IP", String(ip.other_source))
                    detail("Largest / MTU", "\(ip.max_size) / \(mtu) B")
                    detail("Above MTU", String(ip.over_mtu))
                    detail("Fragments", String(ip.fragments))
                    detail("Invalid lengths", String(ip.invalid_length))
                    detail("Header checksum issues", String(ip.checksum_mismatch))
                } else { Text("No IPv4 statistics available.") }
            case .dns:
                if let snapshot = model.snapshot {
                    PanelSection(title: "System DNS") {
                        detail("Search domains", snapshot.searchDomains.isEmpty ? "None" : snapshot.searchDomains.joined(separator: "\n"))
                        if snapshot.resolvers.isEmpty { detail("Resolvers", "Unavailable") }
                        ForEach(snapshot.resolvers.indices, id: \.self) { i in
                            let resolver = snapshot.resolvers[i]
                            detail(resolver.domain, resolver.servers.joined(separator: "\n"))
                        }
                    }
                } else { ProgressView() }
            case .routesSummary:
                if let report = model.report { RouteSummary(model: model, report: report) }
                else { ProgressView() }
            default: EmptyView()
            }
        }
    }

    @ViewBuilder private var serverSettings: some View {
        if let status = model.daemon.status {
            let vpn = status.openvpn
            let id = (vpn.active ? vpn.profile : nil) ?? (model.daemon.profile.isEmpty ? vpn.profile : model.daemon.profile)
            if let id, let servers = status.profile_servers?[id], servers.count > 1 {
                PanelSection(title: "OpenVPN · " + id) {
                    if vpn.profile == id {
                        if let position = vpn.serverPosition { detail("Profile server", position) }
                        if let attempts = vpn.attemptOrder { detail("Servers tried", attempts) }
                    }
                    let manual = vpn.profile == id && vpn.selected_server != nil
                    detail("remote-random", servers.random ? (manual ? "On · overridden" : "On") : "Off")
                    Picker("Next connection", selection: Binding(
                        get: { model.daemon.chosenServer(for: id) ?? 0 },
                        set: { model.daemon.chooseServer($0 == 0 ? nil : $0, for: id) }
                    )) {
                        Text("Automatic").tag(0)
                        ForEach(1...servers.count, id: \.self) { number in
                            Text("Server \(number)").tag(number)
                        }
                    }.pickerStyle(.menu).padding(.horizontal, 8).frame(minHeight: 30)
                    if model.daemon.chosenServer(for: id) != nil {
                        Text("Only this server will be tried until you choose Automatic or quit Tunscale.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
                    }
                }
            }
        }
    }

    private func elapsed(_ seconds: UInt64) -> String {
        if seconds < 60 { return "\(seconds) s" }
        if seconds < 3600 { return "\(seconds / 60) min \(seconds % 60) s" }
        return "\(seconds / 3600) h \(seconds / 60 % 60) min"
    }

    private func detail(_ name: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).fixedSize()
                Spacer(minLength: 6)
                Text(value).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit().multilineTextAlignment(.trailing).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                Text(value).font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5).frame(minHeight: 30)
    }
}
