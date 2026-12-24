// LidAngleGauge.swift — a side view of the MacBook: the deck, the lid at the live hinge angle, and dashed rays
// at the close / open trigger angles (蓋子 tab).
import SlapCore
import SwiftUI

struct LidAngleGauge: View {
    /// Live hinge angle (0 = closed), nil when unknown.
    let angle: Double?
    let closeTrigger: Double
    let openTrigger: Double
    var showTriggers = true

    static let closeColor = Color.orange
    static let openColor = Color.green

    var body: some View {
        Canvas { ctx, size in
            let pivot = CGPoint(x: size.width * 0.42, y: size.height - 8)
            let deck = size.width * 0.52
            let lid = min(size.height - 16, deck)

            var base = Path()
            base.move(to: pivot)
            base.addLine(to: CGPoint(x: pivot.x + deck, y: pivot.y))
            ctx.stroke(base, with: .color(.secondary.opacity(0.7)), style: StrokeStyle(lineWidth: 5, lineCap: .round))

            if showTriggers {
                for (deg, color) in [(closeTrigger, Self.closeColor), (openTrigger, Self.openColor)] {
                    var ray = Path()
                    ray.move(to: pivot)
                    ray.addLine(to: Self.point(pivot, length: lid * 0.95, degrees: deg))
                    ctx.stroke(ray, with: .color(color.opacity(0.85)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            }

            if let angle, angle.isFinite {
                var arc = Path()
                arc.addArc(center: pivot, radius: lid * 0.32, startAngle: .degrees(0),
                           endAngle: .degrees(-Self.clamped(angle)), clockwise: true)
                ctx.stroke(arc, with: .color(.accentColor.opacity(0.45)), lineWidth: 1.5)
                var screen = Path()
                screen.move(to: pivot)
                screen.addLine(to: Self.point(pivot, length: lid, degrees: angle))
                ctx.stroke(screen, with: .color(.accentColor), style: StrokeStyle(lineWidth: 5, lineCap: .round))
            }
            ctx.fill(Path(ellipseIn: CGRect(x: pivot.x - 3.5, y: pivot.y - 3.5, width: 7, height: 7)), with: .color(.primary))
        }
        .frame(width: 150, height: 96)
        .accessibilityElement()
        .accessibilityLabel("蓋子角度示意圖")
        .accessibilityValue(angle.map { L10n.degrees($0) } ?? "未知")
    }

    /// End point of a ray from the hinge: 0° along the deck (to the right), 90° straight up, > 90° leaning back.
    static func point(_ pivot: CGPoint, length: CGFloat, degrees: Double) -> CGPoint {
        let r = clamped(degrees) * .pi / 180
        return CGPoint(x: pivot.x + length * CGFloat(cos(r)), y: pivot.y - length * CGFloat(sin(r)))
    }

    static func clamped(_ degrees: Double) -> Double { degrees.isFinite ? min(max(degrees, 0), 180) : 0 }
}

/// "● 闔蓋 30°   ● 開蓋 20°" legend under the gauge.
struct LidTriggerLegend: View {
    let closeTrigger: Double
    let openTrigger: Double

    var body: some View {
        HStack(spacing: 12) {
            item(LidAngleGauge.closeColor, "闔蓋 \(L10n.degrees(closeTrigger))")
            item(LidAngleGauge.openColor, "開蓋 \(L10n.degrees(openTrigger))")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func item(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(verbatim: text)
        }
    }
}
