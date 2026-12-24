// MotionCueSprites.swift — the 暈車輔助 tab's look cards and static band preview, drawn in SwiftUI (our own
// colours and shapes; the live overlay's sprites are SlapVisual's MotionCuesOverlay). Nothing here animates or
// reads a sensor.
import SlapCore
import SwiftUI

/// One cue dot in a look. `heading` (radians, screen coordinates, 0 = right, π/2 = down) aims the Beacon's beam.
struct MotionCueSprite: View {
    let look: MotionCueLook
    let diameter: CGFloat
    var heading: Double = .pi / 2

    var body: some View {
        Group {
            switch look {
            case .lava: lava
            case .ice: ice
            case .beacon: beacon
            case .simple: simple
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }

    private var lava: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Color(red: 1, green: 0.96, blue: 0.72), Color(red: 1, green: 0.58, blue: 0.12),
                                              Color(red: 0.78, green: 0.16, blue: 0.06)],
                                     center: UnitPoint(x: 0.42, y: 0.38), startRadius: 0, endRadius: diameter * 0.62))
            Circle()
                .fill(Color(red: 1, green: 0.85, blue: 0.4).opacity(0.7))
                .frame(width: diameter * 0.28)
                .blur(radius: diameter * 0.06)
                .offset(x: diameter * 0.1, y: diameter * 0.14)
        }
        .shadow(color: Color(red: 1, green: 0.45, blue: 0.1).opacity(0.75), radius: diameter * 0.22)
    }

    private var ice: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [.white, Color(red: 0.66, green: 0.87, blue: 1), Color(red: 0.12, green: 0.38, blue: 0.78)],
                                     center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: diameter * 0.64))
            Path { p in
                let c = CGPoint(x: diameter / 2, y: diameter / 2), r = diameter * 0.34
                for k in 0..<3 {
                    let a = Double(k) * .pi / 3
                    p.move(to: CGPoint(x: c.x - r * cos(a), y: c.y - r * sin(a)))
                    p.addLine(to: CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a)))
                }
                for k in 0..<6 {
                    let a = Double(k) * .pi / 3
                    let tip = CGPoint(x: c.x + r * 0.62 * cos(a), y: c.y + r * 0.62 * sin(a))
                    for side in [-1.0, 1.0] {
                        p.move(to: tip)
                        p.addLine(to: CGPoint(x: tip.x + r * 0.22 * cos(a + side * 0.7), y: tip.y + r * 0.22 * sin(a + side * 0.7)))
                    }
                }
            }
            .stroke(Color.white.opacity(0.7), lineWidth: max(0.5, diameter * 0.03))
            Circle().strokeBorder(Color.white.opacity(0.65), lineWidth: max(0.5, diameter * 0.04))
        }
        .shadow(color: Color(red: 0.45, green: 0.8, blue: 1).opacity(0.7), radius: diameter * 0.18)
    }

    private var beacon: some View {
        ZStack {
            BeaconBeam()
                .fill(LinearGradient(colors: [Color(red: 1, green: 0.84, blue: 0.4).opacity(0.65), .clear],
                                     startPoint: .center, endPoint: .trailing))
                .frame(width: diameter * 3, height: diameter * 3)
                .rotationEffect(.radians(heading))
            Circle()
                .fill(RadialGradient(colors: [.white, Color(red: 1, green: 0.83, blue: 0.32), Color(red: 0.86, green: 0.55, blue: 0.1)],
                                     center: UnitPoint(x: 0.45, y: 0.4), startRadius: 0, endRadius: diameter * 0.6))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.8), lineWidth: max(0.5, diameter * 0.05)))
                .frame(width: diameter, height: diameter)
        }
        .shadow(color: Color(red: 1, green: 0.78, blue: 0.3).opacity(0.7), radius: diameter * 0.2)
    }

    private var simple: some View {
        Circle().fill(Color.white).blendMode(.difference)
    }
}

/// A soft cone from the centre towards the right edge (rotated by the beacon's heading).
private struct BeaconBeam: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        p.move(to: c)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY - rect.height * 0.2))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.midY + rect.height * 0.2), control: CGPoint(x: rect.maxX + rect.width * 0.04, y: rect.midY))
        p.closeSubpath()
        return p
    }
}

/// A look card: sprite on a dark tile, name, blurb.
struct MotionCueLookCard: View {
    let look: MotionCueLook
    let selected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(look == .simple
                              ? AnyShapeStyle(LinearGradient(colors: [Color(white: 0.92), Color(red: 0.2, green: 0.3, blue: 0.5)],
                                                             startPoint: .leading, endPoint: .trailing))
                              : AnyShapeStyle(Color(white: 0.1)))
                    MotionCueSprite(look: look, diameter: 26, heading: -.pi / 4)
                }
                .frame(height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                Text(verbatim: L10n.motionCueLook(look)).font(.headline)
                Text(verbatim: L10n.motionCueLookDescription(look))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .top)
            .background(RoundedRectangle(cornerRadius: 9)
                .fill(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.motionCueLook(look))
        .accessibilityHint(L10n.motionCueLookDescription(look))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A still of the built-in display with both cue bands for the current settings (size, spread, visibility,
/// count, look). Dot sizes are scaled from points on a 1470-pt-wide display to the preview's width.
struct MotionCueBandPreview: View {
    let settings: MotionCuesSettings
    var reduceMotion = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let scale = w / 1470
            let inner = MotionCuePreviewLayout.innerEdge(spread: settings.spread)
            ZStack(alignment: .topLeading) {
                PretendDesktop()
                ForEach([MotionCueSide.left, .right], id: \.self) { side in
                    Rectangle()
                        .fill(Color.white.opacity(0.06))
                        .frame(width: w * (inner - MotionCuePreviewLayout.outerEdge), height: h)
                        .offset(x: side == .left ? w * MotionCuePreviewLayout.outerEdge : w * (1 - inner))
                }
                ForEach(Array(MotionCuePreviewLayout.dots(settings).enumerated()), id: \.offset) { _, dot in
                    let d = max(3, settings.size * scale)
                    MotionCueSprite(look: settings.look, diameter: d, heading: .pi / 2)
                        .opacity(dot.opacity * (reduceMotion ? 0.6 : 1))
                        .position(x: w * dot.x, y: h * dot.y)
                }
            }
            .frame(width: w, height: h)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .accessibilityElement()
        .accessibilityLabel("暈車輔助預覽")
        .accessibilityValue(L10n.dotsPerSide(settings.dotsPerSide))
    }
}
