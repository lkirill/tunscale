import AppKit

public enum IconState: String, Sendable { case connected, exitNode, off, attention, noDaemon }

/// The "portal with an arrow" mark, drawn on an 18×18 grid with y pointing down.
public enum TunnelIcon {
    public static let grid: CGFloat = 18

    private static func path(_ build: (CGMutablePath) -> Void) -> CGPath { let p = CGMutablePath(); build(p); return p }

    nonisolated(unsafe) private static let arch = path {
        $0.move(to: CGPoint(x: 2, y: 15.5)); $0.addLine(to: CGPoint(x: 2, y: 9))
        $0.addArc(center: CGPoint(x: 9, y: 9), radius: 7, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
        $0.addLine(to: CGPoint(x: 16, y: 15.5))
    }
    nonisolated(unsafe) private static let door = path {
        $0.move(to: CGPoint(x: 6.5, y: 15.5)); $0.addLine(to: CGPoint(x: 6.5, y: 10))
        $0.addArc(center: CGPoint(x: 9, y: 10), radius: 2.5, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
        $0.addLine(to: CGPoint(x: 11.5, y: 15.5)); $0.closeSubpath()
    }
    /// The arch without its right leg, leaving room for the arrow.
    nonisolated(unsafe) private static let openArch = path {
        $0.move(to: CGPoint(x: 2, y: 15.5)); $0.addLine(to: CGPoint(x: 2, y: 9))
        $0.addArc(center: CGPoint(x: 9, y: 9), radius: 7, startAngle: .pi, endAngle: 1.86 * .pi, clockwise: false)
    }
    nonisolated(unsafe) private static let arrow = path {
        $0.move(to: CGPoint(x: 7, y: 12)); $0.addLine(to: CGPoint(x: 16.3, y: 12))
        $0.move(to: CGPoint(x: 13.3, y: 9)); $0.addLine(to: CGPoint(x: 16.3, y: 12)); $0.addLine(to: CGPoint(x: 13.3, y: 15))
    }
    /// The arch with a gap at the top right for the attention dot.
    nonisolated(unsafe) private static let notchedArch = path {
        $0.move(to: CGPoint(x: 2, y: 15.5)); $0.addLine(to: CGPoint(x: 2, y: 9))
        $0.addArc(center: CGPoint(x: 9, y: 9), radius: 7, startAngle: .pi, endAngle: 1.57 * .pi, clockwise: false)
        $0.move(to: CGPoint(x: 16, y: 9)); $0.addLine(to: CGPoint(x: 16, y: 15.5))
    }
    nonisolated(unsafe) private static let slash = path { $0.move(to: CGPoint(x: 2.5, y: 15.5)); $0.addLine(to: CGPoint(x: 15.5, y: 2.5)) }

    /// Where the attention dot goes, on the grid.
    public static let dot = CGRect(x: 12.3, y: 1, width: 5, height: 5)

    /// Draws into a flipped context whose user space is the 18×18 grid.
    public static func draw(_ state: IconState, in ctx: CGContext, color: CGColor, dotColor: CGColor?) {
        func stroke(_ p: CGPath, _ width: CGFloat = 1.7, alpha: CGFloat = 1) {
            ctx.setStrokeColor(color.copy(alpha: alpha * color.alpha)!); ctx.setLineWidth(width)
            ctx.addPath(p); ctx.strokePath()
        }
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        switch state {
        case .connected:
            stroke(arch); stroke(door)
            ctx.setFillColor(color); ctx.addPath(door); ctx.fillPath()
        case .exitNode: stroke(openArch); stroke(arrow, 1.9)
        case .off: stroke(arch, alpha: 0.5); stroke(door, alpha: 0.5)
        case .attention:
            stroke(notchedArch); stroke(door)
            if let dotColor { ctx.setFillColor(dotColor); ctx.fillEllipse(in: dot) }
        case .noDaemon: stroke(arch, alpha: 0.5); stroke(slash)
        }
    }

    /// Menu bar image. A template, so the system tints it; the dot is a separate coloured view.
    public static func menuBarImage(_ state: IconState) -> NSImage {
        let image = NSImage(size: NSSize(width: grid, height: grid), flipped: true) { _ in
            draw(state, in: NSGraphicsContext.current!.cgContext, color: .black, dotColor: nil)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Tunscale, " + state.label
        return image
    }

    /// App icon at `size` pixels, following the macOS icon grid (824 of 1024).
    public static func appIcon(size: Int) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
        let s = CGFloat(size) / 1024
        ctx.scaleBy(x: s, y: s); ctx.translateBy(x: 0, y: 1024); ctx.scaleBy(x: 1, y: -1)
        ctx.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil))
        ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.373, blue: 0.839, alpha: 1)); ctx.fillPath()
        let glyph: CGFloat = 540
        ctx.translateBy(x: 512 - glyph / 2, y: 512 - glyph / 2); ctx.scaleBy(x: glyph / grid, y: glyph / grid)
        draw(.connected, in: ctx, color: .white, dotColor: nil)
        return rep
    }
}

extension IconState {
    public var label: String {
        switch self {
        case .connected: "connected"
        case .exitNode: "connected through an exit node"
        case .off: "disconnected"
        case .attention: "needs attention"
        case .noDaemon: "tunscaled is not running"
        }
    }
}
