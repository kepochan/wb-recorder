import SwiftUI

/// A reception desk bell: a dome, a small knob on top and a flat base wider
/// than the dome, drawn in the foreground colour at the weight of the 15 pt
/// semibold SF Symbols beside it.
struct HotelBellIcon: View {
    var size: CGFloat = 15

    var body: some View {
        Canvas { context, canvas in
            let u = canvas.width / 15
            let ink = GraphicsContext.Shading.style(.primary)

            // Knob.
            context.fill(Path(ellipseIn: CGRect(x: 6.25 * u, y: 0.9 * u, width: 2.5 * u, height: 2.5 * u)), with: ink)
            // Stem between the knob and the dome.
            context.fill(Path(CGRect(x: 7 * u, y: 3 * u, width: 1 * u, height: 1.4 * u)), with: ink)
            // Dome: a half-disc.
            var dome = Path()
            dome.move(to: CGPoint(x: 1.8 * u, y: 11 * u))
            dome.addArc(center: CGPoint(x: 7.5 * u, y: 11 * u), radius: 5.7 * u,
                        startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            dome.closeSubpath()
            context.fill(dome, with: ink)
            // Base, wider than the dome, with a gap above it.
            context.fill(Path(roundedRect: CGRect(x: 0.2 * u, y: 12.2 * u, width: 14.6 * u, height: 2.1 * u),
                              cornerRadius: 1 * u), with: ink)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
