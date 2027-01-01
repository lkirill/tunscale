import AppKit
import UniformTypeIdentifiers
import Security
import ServiceManagement
import SwiftUI
import TunscaleCore
import TunscaleUI

struct MainAppLoginItem: LoginItem {
    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    func set(_ on: Bool) throws { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
}

/// Logins in the user's keychain. macOS asks once whether a newly built Tunscale may read them.
struct Keychain: LoginVault {
    private func query(_ id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Tunscale OpenVPN", kSecAttrAccount: id]
    }
    private func find(_ id: String, _ what: CFString) -> CFTypeRef? {
        var out: CFTypeRef?
        return SecItemCopyMatching(query(id).merging([what: true]) { $1 } as CFDictionary, &out) == errSecSuccess ? out : nil
    }
    /// Attributes are readable without asking the user.
    func user(_ id: String) -> String? { (find(id, kSecReturnAttributes) as? [CFString: Any])?[kSecAttrComment] as? String }
    func load(_ id: String) async -> VPNLogin? {
        await Task.detached {
            guard let user = user(id), let data = find(id, kSecReturnData) as? Data else { return nil }
            return VPNLogin(user: user, password: String(decoding: data, as: UTF8.self))
        }.value
    }
    func save(_ login: VPNLogin?, _ id: String) {
        SecItemDelete(query(id) as CFDictionary)
        guard let login else { return }
        let values: [CFString: Any] = [kSecAttrLabel: "Tunscale OpenVPN: \(id)", kSecAttrComment: login.user, kSecValueData: Data(login.password.utf8)]
        SecItemAdd(query(id).merging(values) { $1 } as CFDictionary, nil)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model: PanelModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private lazy var panel = MenuPanel(root: PanelView(model: model))
    private let dot = DotView()
    private var lastDismiss = Date.distantPast

    override init() {
        let vpns = VPNList { VPNStore(id: $0, vault: Keychain(), preferences: .standard) }
        model = PanelModel(vpns: vpns, loginItem: MainAppLoginItem()) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString($0, forType: .string)
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        model.quit = { NSApp.terminate(nil) }
        model.chooseConfig = { [weak self] in
            self?.panel.dismiss()
            let panel = NSOpenPanel()
            panel.message = "Choose an OpenVPN configuration. Keep the files it names next to it."
            panel.allowedContentTypes = ["ovpn", "conf"].compactMap { UTType(filenameExtension: $0) }
            NSApp.activate()
            return await panel.begin() == .OK ? panel.url : nil
        }
        if let button = item.button {
            button.addSubview(dot)
            if #available(macOS 27, *) {
                // The menu bar draws the selected background only for an expanded
                // interface session; button.highlight(true) has no visible effect.
                item.expandedInterfaceDelegate = self
                panel.statusClickDismisses = true
                panel.onDismiss = { [weak self] in
                    self?.lastDismiss = Date()
                    self?.item.expandedInterfaceSession?.cancel()
                }
            } else {
                button.target = self
                button.action = #selector(togglePanel)
                button.sendAction(on: .leftMouseDown)
            }
        }
        model.showPanel = { [weak self] in self?.showPanel(fresh: false) }
        trackIcon()
        Task {
            await model.daemon.bootstrap(model)
            if model.daemon.status == nil { showPanel(fresh: false) }
        }
    }

    /// Redraws the icon now and again after each change of state.
    private func trackIcon() {
        let state = withObservationTracking { model.daemon.icon } onChange: { [weak self] in
            Task { @MainActor in self?.trackIcon() }
        }
        guard let button = item.button else { return }
        button.image = TunnelIcon.menuBarImage(state)
        button.toolTip = "Tunscale, " + state.label
        dot.isHidden = state != .attention
        let r = TunnelIcon.dot, b = button.bounds, side = TunnelIcon.grid
        let y = (b.height - side) / 2 + (button.isFlipped ? r.minY : side - r.maxY)
        dot.frame = NSRect(x: (b.width - side) / 2 + r.minX, y: y, width: r.width, height: r.height)
    }

    func applicationDidResignActive(_ notification: Notification) {
        if panel.isVisible { panel.dismiss() }
    }

    @objc private func togglePanel() {
        if panel.isVisible { return panel.dismiss() }
        showPanel(fresh: true)
    }

    private func showPanel(fresh: Bool) {
        guard let button = item.button, !panel.isVisible else { return }
        if fresh { model.opened() }
        NSApp.activate()
        panel.show(below: button)
    }

}

@available(macOS 27, *)
extension AppDelegate: @preconcurrency NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        // A second click closes the panel. Its mouse-down may also reach the menu bar,
        // which then begins a new session right after the panel has closed.
        if panel.isVisible { return panel.dismiss() }
        if Date().timeIntervalSince(lastDismiss) < 0.4 { return session.cancel() }
        showPanel(fresh: true)
        if !panel.isVisible { session.cancel() }
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        if panel.isVisible { panel.dismiss() }
    }
}

/// The coloured dot over the template icon. Lets clicks through to the button.
final class DotView: NSView {
    override func draw(_ rect: NSRect) { NSColor.controlAccentColor.setFill(); NSBezierPath(ovalIn: bounds).fill() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
