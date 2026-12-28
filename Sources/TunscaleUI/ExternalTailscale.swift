import AppKit
import SystemConfiguration

/// Status of Apple's VPN services belonging to the other Tailscale clients.
/// Never start or stop a network extension from this check.
package enum ExternalTailscale: Equatable, Sendable {
    case inactive, connected, changing, unknown

    static let identifiers = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"]

    static func classify(_ statuses: [SCNetworkConnectionStatus], appRunning: Bool) -> Self {
        if statuses.contains(.connected) { return .connected }
        if statuses.contains(.connecting) || statuses.contains(.disconnecting) { return .changing }
        if statuses.contains(.invalid) || (statuses.isEmpty && appRunning) { return .unknown }
        return .inactive
    }

    @MainActor static func current() -> Self {
        let running = identifiers.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        guard let store = SCDynamicStoreCreate(nil, "Tunscale" as CFString, nil, nil),
              let entries = SCDynamicStoreCopyMultiple(store, nil,
                ["Setup:/Network/Service/[^/]+/Interface$"] as CFArray) as? [String: Any]
        else { return .unknown }
        var statuses: [SCNetworkConnectionStatus] = []
        for (key, value) in entries {
            guard let entry = value as? [String: Any], let subtype = entry["SubType"] as? String,
                  identifiers.contains(subtype) else { continue }
            let parts = key.split(separator: "/")
            guard parts.count == 5,
                  let connection = SCNetworkConnectionCreateWithServiceID(nil, String(parts[3]) as CFString, nil, nil)
            else { statuses.append(.invalid); continue }
            statuses.append(SCNetworkConnectionGetStatus(connection))
        }
        return classify(statuses, appRunning: running)
    }

    var label: String {
        switch self {
        case .connected: "Connected in Tailscale"
        case .changing: "Tailscale is switching…"
        case .unknown: "Check Tailscale status"
        case .inactive: "Disconnected"
        }
    }

    @MainActor static func openClient() {
        for id in identifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.open(url)
                return
            }
        }
    }
}
