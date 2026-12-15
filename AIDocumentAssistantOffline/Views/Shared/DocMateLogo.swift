import SwiftUI

/// The DocMate mark from the app icon: a bold "D" with a sparkle at its top right.
/// Drawn with shapes (not an image) so the splash screen can animate the sparkle.
/// Coordinates follow the 1024 × 1024 app icon, so the mark sits exactly where it does on the icon.
struct DocMateLogo: View {
    var size: CGFloat = 220
    var letterColor: Color
    var sparkleColor: Color
    var sparkleScale: CGFloat = 1
    var sparkleTurn: Angle = .zero

    private var unit: CGFloat { size / 1024 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            DocMateLetter()
                .fill(letterColor, style: FillStyle(eoFill: true))
            Sparkle()
                .fill(sparkleColor)
                .frame(width: 200 * unit, height: 200 * unit)
                .scaleEffect(sparkleScale)
                .rotationEffect(sparkleTurn)
                .position(x: 785 * unit, y: 273 * unit)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The "D": a rounded outer shape with a hole cut out (even-odd fill).
nonisolated struct DocMateLetter: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 1024
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        let center = p(495, 512)

        var path = Path()
        // Outer edge: 580 tall, so the round side has radius 290.
        path.move(to: p(290, 222))
        path.addLine(to: p(495, 222))
        path.addArc(center: center, radius: 290 * s, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: p(290, 802))
        path.closeSubpath()
        // Inner hole: 340 tall, radius 170.
        path.move(to: p(410, 342))
        path.addLine(to: p(495, 342))
        path.addArc(center: center, radius: 170 * s, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: p(410, 682))
        path.closeSubpath()
        return path
    }
}

/// A four-point star with curved sides.
nonisolated struct Sparkle: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        let k = r * 0.32
        let top = CGPoint(x: c.x, y: c.y - r)
        let right = CGPoint(x: c.x + r, y: c.y)
        let bottom = CGPoint(x: c.x, y: c.y + r)
        let left = CGPoint(x: c.x - r, y: c.y)

        var path = Path()
        path.move(to: top)
        path.addCurve(to: right, control1: CGPoint(x: c.x, y: c.y - k), control2: CGPoint(x: c.x + k, y: c.y))
        path.addCurve(to: bottom, control1: CGPoint(x: c.x + k, y: c.y), control2: CGPoint(x: c.x, y: c.y + k))
        path.addCurve(to: left, control1: CGPoint(x: c.x, y: c.y + k), control2: CGPoint(x: c.x - k, y: c.y))
        path.addCurve(to: top, control1: CGPoint(x: c.x - k, y: c.y), control2: CGPoint(x: c.x, y: c.y - k))
        path.closeSubpath()
        return path
    }
}
