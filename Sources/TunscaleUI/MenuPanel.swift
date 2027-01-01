import AppKit
import SwiftUI

/// A menu-material window that can still take focus for search, passwords and OTP.
@MainActor
package final class MenuPanel: NSPanel {
    package override var canBecomeKey: Bool { true }
    private var anchor: NSPoint = .zero
    private var available = NSRect.zero
    private var outsideClick: Any?
    private var localClick: Any?
    private weak var button: NSStatusBarButton?
    /// Called once each time a visible panel closes, whatever closed it.
    package var onDismiss: (() -> Void)?
    /// Close on a click on the status button. Set when no button action toggles the panel.
    package var statusClickDismisses = false

    package init<Content: View>(root: Content) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = .popUpMenu
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        contentView = effect
        let host = NSHostingView(rootView: root.fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] size in
                self?.resize(to: size)
            })
        host.sizingOptions = [.intrinsicContentSize]
        effect.addSubview(host)
        host.autoresizingMask = [.width, .height]
        effect.frame.size = host.fittingSize
        host.frame = effect.bounds
    }

    private func resize(to size: CGSize) {
        guard size.width > 0, size.height > 0, !available.isEmpty else { return }
        var rect = NSRect(origin: .zero, size: size)
        rect.origin.x = max(available.minX, min(round(anchor.x - size.width / 2), available.maxX - size.width))
        rect.origin.y = max(available.minY, anchor.y - size.height)
        if frame != rect {
            setFrame(rect, display: true)
            invalidateShadow()
        }
    }

    package func show(below button: NSStatusBarButton) {
        guard let window = button.window, let screen = window.screen else { return }
        self.button = button
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        present(at: NSPoint(x: rect.midX, y: min(screen.visibleFrame.maxY, rect.minY) - 3),
                within: screen.visibleFrame.insetBy(dx: 5, dy: 0))
    }

    package func present(at point: NSPoint, within bounds: CGRect) {
        guard !isVisible, let host = contentView?.subviews.first else { return }
        anchor = point
        available = bounds
        resize(to: host.intrinsicContentSize)
        makeKeyAndOrderFront(nil)
        button?.highlight(true)
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] event in
            self?.dismissUnlessStatusClick(event)
        }
        localClick = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            // Swallow the closing click so that the button does not start a new session.
            if let self, self.statusClickDismisses, event.type == .leftMouseDown, self.isStatusClick() {
                self.dismiss()
                return nil
            }
            if let self, event.window !== self, event.window !== self.button?.window,
               event.window?.parent !== self, (event.window?.level ?? .normal) < self.level {
                self.dismissUnlessStatusClick(event)
            }
            return event
        }
    }

    // A menu bar click can arrive without the button's window. Let its action
    // toggle the panel before any outside-click handler changes visibility.
    private func dismissUnlessStatusClick(_ event: NSEvent) {
        if event.type == .leftMouseDown, !statusClickDismisses, isStatusClick() { return }
        dismiss()
    }

    private func isStatusClick() -> Bool {
        guard let button, let window = button.window else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation)
    }

    // The accessory app has no Edit menu to dispatch these commands.
    // Keep standard text editing shortcuts in AppKit's focused field editor.
    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              let editor = firstResponder as? NSTextView, editor.isFieldEditor else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if mods == .command {
            switch key {
            case "c", "с":
                editor.copy(nil)
                return true
            case "a", "ф":
                editor.selectAll(nil)
                return true
            case "v", "м":
                guard editor.isEditable else { return super.performKeyEquivalent(with: event) }
                editor.paste(nil)
                return true
            case "x", "ч":
                guard editor.isEditable else { return super.performKeyEquivalent(with: event) }
                editor.cut(nil)
                return true
            case "z", "я":
                guard editor.isEditable else { return super.performKeyEquivalent(with: event) }
                editor.undoManager?.undo()
                return true
            default:
                return super.performKeyEquivalent(with: event)
            }
        }
        if mods == [.command, .shift], editor.isEditable, key == "z" || key == "я" {
            editor.undoManager?.redo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    package override func cancelOperation(_ sender: Any?) { dismiss() }

    package func dismiss() {
        let wasVisible = isVisible
        defer { if wasVisible { onDismiss?() } }
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        if let localClick { NSEvent.removeMonitor(localClick) }
        outsideClick = nil
        localClick = nil
        button?.highlight(false)
        orderOut(nil)
    }
}
