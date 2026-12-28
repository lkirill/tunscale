import AppKit
import SwiftUI
import TunscaleCore
import TunscaleUI

/// A live compositor comparison. Bitmap renders cannot reproduce behind-window blending.
@MainActor
func compareMaterials(_ status: RustStatus, smoke: Bool) async throws {
    let list = VPNList { VPNStore(id: $0, vault: StubVault()) }
    list.sync(["demo"])
    let model = PanelModel(vpns: list, loginItem: NoLoginItem()) { _ in }
    model.daemon.status = status
    let desktop = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 420),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
    desktop.isReleasedWhenClosed = false
    desktop.title = "Tunscale · Сравнение фона на тестовых данных"
    desktop.backgroundColor = NSColor(srgbRed: 0.06, green: 0.36, blue: 0.61, alpha: 1)
    desktop.center()
    let canvas = desktop.contentView!
    for (i, title) in ["Было · regularMaterial", "Новый фон · NSPopover", "Для сравнения · menu"].enumerated() {
        let label = NSTextField(labelWithString: title)
        label.textColor = .white
        label.alignment = .center
        label.frame = NSRect(x: i * 340, y: 375, width: 340, height: 22)
        canvas.addSubview(label)
    }
    desktop.orderFrontRegardless()
    if !smoke { desktop.makeKeyAndOrderFront(nil) }
    // Never allow interaction with live controls in the renderer.
    desktop.ignoresMouseEvents = smoke
    let content = PanelView(model: model).allowsHitTesting(false)
    var popovers = [NSPopover]()
    for i in 0...1 {
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        let host = NSHostingController(rootView: i == 0 ? AnyView(content.background(.regularMaterial)) : AnyView(content))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.show(relativeTo: NSRect(x: 169 + 340*i, y: 364, width: 2, height: 2), of: canvas, preferredEdge: .minY)
        popovers.append(popover)
    }
    let menu = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    menu.isOpaque = false
    menu.backgroundColor = .clear
    menu.hasShadow = true
    let effect = NSVisualEffectView()
    effect.material = .menu
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 12
    effect.layer?.masksToBounds = true
    let host = NSHostingView(rootView: content)
    effect.frame.size = host.fittingSize
    host.frame = effect.bounds
    effect.addSubview(host)
    menu.contentView = effect
    menu.setContentSize(host.fittingSize)
    menu.setFrameTopLeftPoint(desktop.convertPoint(toScreen: NSPoint(x: 700, y: 354)))
    desktop.addChildWindow(menu, ordered: .above)
    menu.orderFrontRegardless()
    try await Task.sleep(for: .milliseconds(500))
    func inspect(_ v: NSView) -> [String] {
        let own = (v as? NSVisualEffectView).map { ["material=\($0.material.rawValue) behindWindow=\($0.blendingMode == .behindWindow)"] } ?? []
        return own + v.subviews.flatMap { inspect($0) }
    }
    for p in popovers {
        guard p.isShown, let window = p.contentViewController?.view.window,
              window.isVisible, let root = window.contentView?.superview else { throw CocoaError(.coderInvalidValue) }
        guard window.frame.width >= 300, !inspect(root).isEmpty else { throw CocoaError(.coderInvalidValue) }
        print("Popover", window.frame, inspect(root))
    }
    guard menu.isVisible, menu.frame.width == 300 else { throw CocoaError(.coderInvalidValue) }
    print("Menu", menu.frame, inspect(effect))
    if !smoke {
        while desktop.isVisible { try await Task.sleep(for: .milliseconds(200)) }
    }
    popovers.forEach { $0.close() }
    menu.orderOut(nil)
    desktop.orderOut(nil)
}

@MainActor
func runComparison(_ status: RustStatus) -> Never {
    Task {
        do { try await compareMaterials(status, smoke: false) }
        catch { print(error); exit(1) }
        NSApp.terminate(nil)
    }
    NSApp.run()
    exit(0)
}

/// Exercise the production window with fixture data, without bootstrapping a daemon.
@MainActor
func checkMenuPanel(_ status: RustStatus) async throws {
    let list = VPNList { VPNStore(id: $0, vault: StubVault()) }
    list.sync(["demo"])
    let model = PanelModel(vpns: list, loginItem: NoLoginItem()) { _ in }
    model.daemon.status = status
    model.readNetwork = { NetworkSnapshot(dns: "", table: "", interfaces: [:]) }
    let menu = MenuPanel(root: PanelView(model: model).allowsHitTesting(false))
    menu.ignoresMouseEvents = true
    defer { menu.dismiss() }
    guard let screen = NSScreen.main else { throw CocoaError(.coderInvalidValue) }
    let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
    let top = bounds.maxY
    menu.present(at: CGPoint(x: bounds.maxX - 10, y: top), within: bounds)
    var heights = Set<CGFloat>()
    for page in [PanelModel.Page.main, .settings, .diagnostics, .vpnStatus, .meshSettings] {
        model.page = page
        model.daemon.screen = page == .main ? .home : .settings
        try await Task.sleep(for: .milliseconds(180))
        print("Menu", page, menu.frame, menu.contentView?.subviews.first?.frame as Any)
        guard menu.isVisible, menu.canBecomeKey, menu.frame.width == 300, menu.frame.height > 100,
              menu.frame.maxY == top, menu.frame.maxX == bounds.maxX,
              let effect = menu.contentView as? NSVisualEffectView, effect.material == .menu,
              effect.blendingMode == .behindWindow, effect.state == .active,
              effect.subviews.first?.frame == effect.bounds else { throw CocoaError(.coderInvalidValue) }
        heights.insert(menu.frame.height)
    }
    guard heights.count >= 3 else { throw CocoaError(.coderInvalidValue) }
    menu.cancelOperation(nil)
    print("Dismissed", !menu.isVisible)
    guard !menu.isVisible else { throw CocoaError(.coderInvalidValue) }
    menu.present(at: CGPoint(x: bounds.midX, y: top), within: bounds)
    try await Task.sleep(for: .milliseconds(100))
    print("Reopened", menu.isVisible, menu.frame, bounds.midX)
    guard menu.isVisible, abs(menu.frame.midX - bounds.midX) < 1 else { throw CocoaError(.coderInvalidValue) }
    print("PASS: native menu material, resizing, screen edge, cancel and reopen")
}
