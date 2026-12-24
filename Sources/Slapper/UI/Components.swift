// Components.swift — small views shared by the menu panel, the settings tabs and onboarding.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

/// "● 感測器：運作中" with a status-colored dot (prefix omitted inside a labeled row).
struct SensorStatusLine: View {
    let state: AccelState
    let enabled: Bool
    var showPrefix = true

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(verbatim: (showPrefix ? "感測器：" : "") + L10n.sensorStatus(state, enabled: enabled))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var color: Color {
        switch state {
        case .streaming: .green
        case .starting, .stalled: .orange
        case .failed: .red
        case .stopped: .gray
        }
    }
}

/// One AppNotice: icon by kind, text, optional action button.
struct NoticeBanner: View {
    let notice: AppNotice
    let onAction: (NoticeAction) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: NoticeStyle.symbol(notice.kind))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: notice.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let action = notice.action {
                    Button(L10n.noticeAction(action)) { onAction(action) }
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(8)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var tint: Color {
        switch notice.kind {
        case .info: .blue
        case .warning: .orange
        case .error: .red
        }
    }
}

/// A slider with a title + readout above and descriptive labels under both ends
/// ("輕輕碰就響" … "用力拍才響"). The binding receives raw slider values; quantise in the binding's setter.
struct EndLabeledSlider: View {
    let title: String
    let readout: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let leading: String
    let trailing: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                Spacer()
                Text(verbatim: readout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityValue(readout)
            HStack {
                Text(leading)
                Spacer()
                Text(trailing)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// The pack's emoji or SF Symbol (manifest `symbol`), else a category symbol.
struct PackSymbolView: View {
    let summary: PackSummary
    var size: CGFloat = 18

    var body: some View {
        Group {
            if let s = summary.symbol, !s.isEmpty, !PackListLogic.looksLikeSFSymbol(s) {
                Text(verbatim: s).font(.system(size: size))
            } else {
                let name = summary.symbol.flatMap { Symbols.exists($0) ? $0 : nil }
                    ?? Symbols.resolved(PackListLogic.defaultSymbol(for: summary.category), fallback: "speaker.wave.2.fill")
                Image(systemName: name)
                    .font(.system(size: size * 0.85))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size + 8, height: size + 4)
        .accessibilityHidden(true)
    }
}

/// Small rounded tag ("內建", "輕重分組").
struct TagLabel: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(verbatim: text)
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(tint)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

/// Horizontal live meter with a threshold marker (slap test).
struct LevelMeter: View {
    /// 0...1 fill.
    let fraction: Double
    /// 0...1 position of the threshold marker, nil for none.
    let marker: Double?
    var height: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(fillColor)
                    .frame(width: max(height, geo.size.width * fraction))
                    .opacity(fraction > 0.001 ? 1 : 0)
                if let marker {
                    Rectangle()
                        .fill(Color.primary.opacity(0.7))
                        .frame(width: 2, height: height + 6)
                        .offset(x: geo.size.width * marker - 1)
                }
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("即時力道")
        .accessibilityValue(L10n.percent(fraction))
    }

    private var fillColor: Color {
        guard let marker else { return .accentColor }
        return fraction >= marker ? .green : .accentColor
    }
}
