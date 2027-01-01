import Foundation

public enum ControlServer {
    public static func validated(_ input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.contains("://") { value = "https://" + value }
        while value.hasSuffix("/") && !value.hasSuffix("://") { value.removeLast() }
        guard value.hasPrefix("https://"), !value.contains(" "), URL(string: value)?.host()?.isEmpty == false,
              let url = URLComponents(string: value), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        // Keep the exact normalized string used by tunscaled for existing identity directories.
        return value
    }

    private static func hosted(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return false }
        return host == "tailscale.com" || host.hasSuffix(".tailscale.com")
    }

    public static func preferred(saved: String?, fallback: String) -> String {
        if let saved, let url = validated(saved) { return url }
        if let value = validated(fallback), let url = URL(string: value), !hosted(url) { return value }
        return ""
    }

    public static func browserURL(_ login: String, server: String) -> URL? {
        guard let value = validated(server), let control = URL(string: value),
              let url = URL(string: login), url.scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, hosted(control) || !hosted(url) else { return nil }
        return url
    }
}

public struct RustStatus: Decodable, Sendable {
    public struct Peer: Decodable, Sendable {
        public let id: String?
        public let exit: Bool?
        public var selectable: Bool {
            exit == true && id?.isEmpty == false && online != false && expired != true
        }
        public let host: String
        public let dns_name: String?
        public var name: String { dns_name?.split(separator: ".").first.map(String.init) ?? (host.isEmpty ? "Unnamed device" : host) }
        public func matches(_ query: String) -> Bool {
            query.isEmpty || [name, dns_name ?? "", host, ip].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        public let ip: String
        public let online: Bool?
        public let rx, tx: UInt64?
        public let handshake, expired, direct, peer_relay: Bool?
        public let relay: String?
    }
    public struct DNS: Decodable, Sendable {
        public let servers: [String]
        public let match_domains: [String]
    }
    public struct Channel: Decodable, Sendable {
        public let state: String
        public let uptime, unanswered, renewals: UInt64
        public let last_rx, last_renewal: UInt64?
        public var label: String {
            switch state {
            case "stalled": "No incoming data"
            case "receiving": "Receiving"
            case "waiting": "Waiting for data"
            case "idle": "Idle"
            default: "Unknown"
            }
        }
    }
    public struct OutboundIPv4: Decodable, Sendable {
        public let packets, other_source, invalid_length, checksum_mismatch: UInt64
        public let over_mtu, fragments, max_size: UInt64
    }

    public struct Ingress: Decodable, Sendable {
        public struct Writes: Decodable, Sendable {
            public let packets, errors: UInt64
            public let last: UInt64?
        }
        public struct Delta: Decodable, Sendable {
            public let frames, bytes, data, control, keepalives, occ: UInt64
            public var summary: String {
                if frames == 0 { return "No frames" }
                if keepalives > 0 && data == keepalives + occ && frames == data + control {
                    return occ > 0 || control > 0 ? "Service traffic only" : "Keepalives only"
                }
                if data == 0 && control > 0 { return "Control only" }
                return "Frames received"
            }
        }
        public let frames, data, control, occ, queued: UInt64
        public let last_frame, last_keepalive, last_gateway: UInt64?
        public let bad_control, malformed, no_key, open_failed, framing: UInt64
        public let writes: Writes?
        public let since_payload: Delta?
    }

    public struct Link: Decodable, Sendable {
        public let ingress: Ingress?
        public let outbound: OutboundIPv4?
        public let auth_updates, mtu: UInt64?
        public let channel: Channel?
        public let tx, rx, keepalives, drops: UInt64?
        public let remote_number, remote_count, selected_server: Int?
        public let server_attempts: [Int]?
        public var attemptOrder: String? {
            guard let attempts = server_attempts, !attempts.isEmpty else { return nil }
            return attempts.map(String.init).joined(separator: " → ")
        }
        public let send_errors, receive_errors: UInt64?
        public let gateway_check: String?
        public var gatewayResult: String? {
            guard stalled else { return nil }
            switch gateway_check {
            case "checking": return "Checking…"
            case "answered": return "Reply received"
            case "not_sent": return "Not sent"
            case "unconfirmed": return "Unconfirmed"
            default: return nil
            }
        }
        public var serverPosition: String? {
            guard let count = remote_count, count > 1, let number = remote_number,
                  (1...count).contains(number) else { return nil }
            return "\(number) of \(count)"
        }
        public var stalled: Bool { state == "up" && channel?.state == "stalled" }
        public let state: String
        public let prompt_id: UInt64?
        public let challenge: String?
        public let code_only: Bool?
        public let control_url, address, error, auth_url, magic_dns, profile, interface: String?
        public let routes: [String]?
        public let peers: [Peer]?
        public let live_derps: Int?
        public let exit_id, active_exit_id: String?
        public let allow_lan, accept_dns, accept_routes: Bool?
        public func preferredProfile(installed: [String], saved: String?, fallback: String?) -> String? {
            [profile, saved, fallback].compactMap { $0 }.first(where: installed.contains) ?? installed.first
        }
        public var controlServer: String? { control_url.flatMap(ControlServer.validated) }
        public var exitNodes: [Peer] {
            (peers ?? []).filter { $0.exit == true && $0.id?.isEmpty == false }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        public var selectedExit: Peer? {
            guard let exit_id else { return nil }
            return peers?.first { $0.id == exit_id }
        }
        public var exitUnavailable: Bool {
            exit_id != nil && (active_exit_id != exit_id || selectedExit?.selectable != true)
        }
        public let dns_skipped: Bool?
        public let dns: DNS?
        public var active: Bool { ["up", "connecting", "waiting"].contains(state) }
        public var label: String {
            switch state {
            case "connecting": "Connecting…"
            case "up": stalled ? "No replies" : "Connected"
            case "failed": "Failed"
            case "needs_login": "Sign in again"
            case "waiting": "Waiting for login"
            default: "Disconnected"
            }
        }
    }
    public struct Overlap: Decodable, Sendable {
        public let tailscale, openvpn, kind: String
    }
    public struct ProfileServers: Decodable, Sendable {
        public let count: Int
        public let random: Bool
    }
    public let profile_servers: [String: ProfileServers]?
    public let profiles: [String]?
    public let api, pid: Int
    public let native: Bool
    public let tailscale, openvpn: Link
    public let overlaps: [Overlap]

    public var connectionSummary: String {
        if openvpn.stalled { return "OpenVPN needs attention" }
        let count = [tailscale, openvpn].filter { $0.state == "up" }.count
        if count == 2 { return "2 VPNs connected" }
        if count == 1 { return "1 VPN connected" }
        if tailscale.state == "waiting" || openvpn.state == "waiting" { return "Waiting for login" }
        if tailscale.active || openvpn.active { return "Connecting…" }
        return "Disconnected"
    }

    public var routeSources: [RouteSource] {
        func source(_ link: Link, _ name: String) -> RouteSource? {
            guard link.state == "up" else { return nil }
            var prefixes: [IPv4Prefix: String] = [:]
            for route in link.routes ?? [] {
                if let prefix = IPv4Prefix(route) { prefixes[prefix] = name }
            }
            return RouteSource(name: name, address: link.address, announcements: prefixes)
        }
        return [source(tailscale, "Tailscale"),
                source(openvpn, openvpn.profile.map { "OpenVPN · " + $0 } ?? "OpenVPN")].compactMap { $0 }
    }
}

public struct RustRequest: Encodable, Sendable {
    public struct Login: Encodable, Sendable {
        public var control, auth_key, username, password, otp: String?
        public var interactive: Bool?
        public var routes = false, dns = false
        public init() {}
    }
    public enum Change: Encodable, Sendable {
        case exitNode(String?), trialExit(String), allowLAN(Bool), dns(Bool), routes(Bool)
        public func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .exitNode(.some(let id)): try value.encode(["exit_node": id])
            case .trialExit(let id): try value.encode(["trial_exit": id])
            case .exitNode(nil): try value.encode("clear_exit")
            case .allowLAN(let on): try value.encode(["allow_lan": on])
            case .dns(let on): try value.encode(["accept_dns": on])
            case .routes(let on): try value.encode(["accept_routes": on])
            }
        }
    }
    private(set) var server_number: Int?
    public init(openVPN profile: String, server: Int?, login: Login) {
        self.init("up", vpn: "openvpn", profile: profile, login: login)
        server_number = server
    }
    private var config: String?
    private var replace: Bool?
    public init(save profile: String, config: String, replacing: Bool) {
        self.init("save_profile", profile: profile)
        self.config = config
        self.replace = replacing
    }
    private(set) var prompt_id: UInt64?
    let change: Change?
    public init(answer id: UInt64, profile: String, login: Login) {
        self.init("answer", profile: profile, login: login)
        prompt_id = id
    }
    public init(change: Change) {
        self.change = change
        cmd = "configure"; vpn = nil; profile = nil; login = nil
    }
    public var startsTailscale: Bool { cmd == "up" && vpn == "tailscale" }
    let cmd: String
    let vpn, profile: String?
    let login: Login?
    public init(_ cmd: String, vpn: String? = nil, profile: String? = nil, login: Login? = nil) {
        change = nil
        self.cmd = cmd; self.vpn = vpn; self.profile = profile; self.login = login
    }
}

public struct RustClient: Sendable {
    private struct Reply: Decodable { let ok: Bool; let status: RustStatus?; let error: String? }
    private let path: String
    private let owner: uid_t
    public init() {
        path = "/var/run/net.tunscale.tunscaled-\(getuid()).sock"
        owner = 0
    }

    // Only the isolated integration test uses a non-root socket.
    init(testSocket: String) { path = testSocket; owner = getuid() }

    public func send(_ request: RustRequest) async throws -> RustStatus {
        try await Task.detached {
            let conn = try UnixConnection(path: path, readTimeout: 12)
            defer { conn.close() }
            guard conn.peerUID() == owner else { throw SetupError.failed("Unexpected tunscaled owner.") }
            var line = try JSONEncoder().encode(request)
            guard line.count < 2 << 20 else { throw SetupError.failed("Configuration too large.") }
            line.append(10)
            try conn.write(line)
            var reply = Data()
            while let chunk = try conn.read() {
                reply.append(chunk)
                guard reply.count <= 8 << 20 else { throw SetupError.failed("Response too large.") }
                if reply.last == 10 { break }
            }
            let decoded = try JSONDecoder().decode(Reply.self, from: reply)
            guard decoded.ok, let status = decoded.status, status.api == 1 else {
                throw SetupError.failed(decoded.error ?? "Incompatible tunscaled.")
            }
            return status
        }.value
    }

    public func attach() async throws -> RustStatus {
        let next = try await send(RustRequest("status"))
        guard next.profiles != nil else { throw SetupError.failed("Update the tunscaled service.") }
        guard next.native else { throw SetupError.failed("Expected a system VPN service.") }
        return next
    }
}
