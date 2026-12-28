import AppKit
import Observation
import TunscaleCore

/// "Launch at login", behind a protocol so that rendering and tests never register anything.
@MainActor public protocol LoginItem {
    var isEnabled: Bool { get }
    func set(_ on: Bool) throws
}

@Observable @MainActor
public final class PanelModel {
    public enum Page: Equatable, Sendable {
        case main, diagnostics, routesSummary, routes, route(TunnelRoute.ID)
        case settings, serviceInfo, vpn(String)
        case meshSettings, profilesSettings, advanced
        case meshStatus, vpnStatus, dns, servers, counters, incoming, outbound
    }

    public let daemon = DaemonModel()
    public var page = Page.main
    public var query = ""
    public var snapshot: NetworkSnapshot?
    public private(set) var report: RouteReport?
    public var routeQuery = ""
    public var routeSource: Int?
    public var overlapsOnly = false
    public var destinations: [String: String] = [:]
    @ObservationIgnored package var interfaceNames: () -> [String: String] = NetworkSnapshot.interfaceNames
    @ObservationIgnored public var lookupRoute: @Sendable (String) async -> String? = { await RouteReport.lookup($0) }

    public func showRoutes(source: Int? = nil, overlaps: Bool = false) {
        routeQuery = ""
        routeSource = source
        overlapsOnly = overlaps
        page = .routes
    }

    public func showRoute(_ id: TunnelRoute.ID) {
        destinations = [:]
        page = .route(id)
    }

    @ObservationIgnored public var readNetwork: @Sendable () async -> NetworkSnapshot = { await NetworkSnapshot.read() }

    public func refreshNetwork() async {
        let result = await readNetwork()
        guard !Task.isCancelled else { return }
        snapshot = result
        if let status = daemon.status {
            report = RouteReport(snapshot: result, sources: status.routeSources)
            return
        }
        report = nil
    }

    public private(set) var copied: String?
    public private(set) var launchAtLogin: Bool

    public var confirmingVPNRemoval = false
    /// What is being typed for openvpn. The password leaves here as soon as it is sent.
    public var vpnUser = ""
    public var vpnSave = true
    public var vpnPassword = ""
    public var vpnCode = ""

    public let vpns: VPNList
    @ObservationIgnored public var chooseConfig: @MainActor () async -> URL? = { nil }
    @ObservationIgnored public var showPanel: @MainActor () -> Void = {}
    @ObservationIgnored private let loginItem: any LoginItem
    @ObservationIgnored private let copy: @MainActor (String) -> Void
    @ObservationIgnored private var copiedReset: Task<Void, Never>?
    @ObservationIgnored public var quit: @MainActor () -> Void = {}

    public init(vpns: VPNList, loginItem: any LoginItem, copy: @escaping @MainActor (String) -> Void) {
        self.vpns = vpns
        self.loginItem = loginItem
        self.copy = copy
        launchAtLogin = loginItem.isEnabled
    }

    public func copyText(_ text: String) {
        guard !text.isEmpty else { return }
        copy(text)
        copied = text
        copiedReset?.cancel()
        copiedReset = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
    }

    public func setLaunchAtLogin(_ on: Bool) {
        do { try loginItem.set(on) } catch {
            let message = "Couldn’t change the login item: \(error.localizedDescription)"
            daemon.error = message
        }
        launchAtLogin = loginItem.isEnabled
    }

    public func opened() {
        daemon.refreshExternalTailscale()
        daemon.clear()
        daemon.screen = .home
        daemon.selectedPeer = nil
        page = .main
        confirmingVPNRemoval = false
        query = ""
        launchAtLogin = loginItem.isEnabled
        if daemon.status == nil { Task { await daemon.retry(self) } }
    }

    public func addVPN(replacing id: String? = nil) async {
        guard !daemon.busy, let url = await chooseConfig() else { return showPanel() }
        defer { showPanel() }
        do {
            let config = try OpenVPNConfig.prepare(url)
            let name = id ?? OpenVPNConfig.id(for: url, taken: vpns.items.map(\.id))
            try await daemon.changeProfile(RustRequest(save: name, config: config, replacing: id != nil))
            daemon.chooseServer(nil, for: name)
            page = .profilesSettings
        } catch { daemon.error = error.localizedDescription }
    }

    public func removeVPN(_ item: VPNStore) async {
        confirmingVPNRemoval = false
        do {
            try await daemon.changeProfile(RustRequest("remove_profile", profile: item.id))
            daemon.chooseServer(nil, for: item.id)
            item.otpOnly = false
            item.forgetOTPUsername()
            item.forgetLogin()
            page = .profilesSettings
        } catch { daemon.error = error.localizedDescription }
    }
}
