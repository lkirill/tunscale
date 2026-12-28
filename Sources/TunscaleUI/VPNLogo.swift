import SwiftUI

enum VPNLogo: View {
    case tailscale, openVPN

    var body: some View {
        switch self {
        case .tailscale:
            // Tailscale's nine-dot mark, with the three middle dots and lower stem lit.
            VStack(spacing: 2.2) {
                ForEach(0..<3) { row in
                    HStack(spacing: 2.2) {
                        ForEach(0..<3) { col in
                            Circle().frame(width: 4.5, height: 4.5)
                                .opacity(row == 1 || (row == 2 && col == 1) ? 1 : 0.38)
                        }
                    }
                }
            }
        case .openVPN:
            OpenVPNMark().frame(width: 18, height: 18)
        }
    }
}

// Monochrome OpenVPN mark from Simple Icons (CC0), in its 24-point view box.
private struct OpenVPNMark: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 12, y: 0.357))
        p.addCurve(to: CGPoint(x: 0, y: 12.254), control1: CGPoint(x: 5.385, y: 0.357), control2: CGPoint(x: 0, y: 5.69))
        p.addCurve(to: CGPoint(x: 5.896, y: 22.458), control1: CGPoint(x: 0, y: 16.614), control2: CGPoint(x: 2.358, y: 20.407))
        p.addLine(to: CGPoint(x: 6.666, y: 17.382))
        p.addCurve(to: CGPoint(x: 4.82, y: 12.663), control1: CGPoint(x: 5.5, y: 16), control2: CGPoint(x: 4.82, y: 14.45))
        p.addCurve(to: CGPoint(x: 11.95, y: 5.587), control1: CGPoint(x: 4.82, y: 8.766), control2: CGPoint(x: 8, y: 5.587))
        p.addCurve(to: CGPoint(x: 19.076, y: 12.663), control1: CGPoint(x: 15.898, y: 5.587), control2: CGPoint(x: 19.076, y: 8.767))
        p.addCurve(to: CGPoint(x: 17.23, y: 17.433), control1: CGPoint(x: 19.076, y: 14.51), control2: CGPoint(x: 18.359, y: 16.151))
        p.addLine(to: CGPoint(x: 18, y: 22.51))
        p.addCurve(to: CGPoint(x: 24, y: 12.252), control1: CGPoint(x: 21.59, y: 20.46), control2: CGPoint(x: 24, y: 16.611))
        p.addCurve(to: CGPoint(x: 12, y: 0.357), control1: CGPoint(x: 24, y: 5.69), control2: CGPoint(x: 18.615, y: 0.357))
        p.closeSubpath()
        p.addEllipse(in: CGRect(x: 8.154, y: 8.514, width: 7.59, height: 7.59))
        p.move(to: CGPoint(x: 10.9, y: 14.5))
        p.addLine(to: CGPoint(x: 13.1, y: 14.5))
        p.addLine(to: CGPoint(x: 14.77, y: 23.643))
        p.addLine(to: CGPoint(x: 9.13, y: 23.643))
        p.closeSubpath()
        return p.applying(.init(scaleX: rect.width / 24, y: rect.height / 24))
    }
}
