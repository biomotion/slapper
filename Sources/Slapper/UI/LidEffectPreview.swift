// LidEffectPreview.swift — the 畫面效果 tab's preview: a pretend desktop (our own drawing, never a capture) folded
// by a LidEffectFrame (tilt around the bottom edge with perspective, top feather, three masked blur layers,
// corner/top shade), the preview card (angle readout, drag slider, 跟著我的蓋子, ▶ 播放預覽) and the style cards.
import AppKit
import SlapCore
import SwiftUI

/// A small made-up desktop: wallpaper, menu bar, clock, two windows and a dock (detail near the top, so the blur
/// and the fold read clearly).
struct PretendDesktop: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(red: 0.16, green: 0.18, blue: 0.42), Color(red: 0.09, green: 0.45, blue: 0.52),
                                        Color(red: 0.96, green: 0.58, blue: 0.33)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle()
                    .fill(Color(red: 1, green: 0.85, blue: 0.55).opacity(0.55))
                    .frame(width: w * 0.32)
                    .blur(radius: w * 0.02)
                    .offset(x: w * 0.62, y: h * 0.52)
                Rectangle()
                    .fill(Color.white.opacity(0.28))
                    .frame(width: w, height: max(3, h * 0.045))
                HStack(spacing: w * 0.02) {
                    ForEach(0..<4, id: \.self) { _ in
                        Capsule().fill(Color.white.opacity(0.8)).frame(width: w * 0.045, height: max(1.5, h * 0.016))
                    }
                }
                .offset(x: w * 0.03, y: h * 0.014)
                Text(verbatim: "22:41")
                    .font(.system(size: max(6, h * 0.17), weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: w)
                    .offset(y: h * 0.1)
                Text(verbatim: "SLAPPER")
                    .font(.system(size: max(4, h * 0.05), weight: .heavy))
                    .tracking(max(0.5, w * 0.008))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: w)
                    .offset(y: h * 0.31)
                RoundedRectangle(cornerRadius: max(1, w * 0.012))
                    .fill(Color.white.opacity(0.88))
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.black.opacity(0.12)).frame(height: max(2, h * 0.035))
                    }
                    .frame(width: w * 0.34, height: h * 0.3)
                    .offset(x: w * 0.08, y: h * 0.44)
                RoundedRectangle(cornerRadius: max(1, w * 0.012))
                    .fill(Color(red: 0.12, green: 0.13, blue: 0.16).opacity(0.92))
                    .frame(width: w * 0.3, height: h * 0.22)
                    .offset(x: w * 0.5, y: h * 0.5)
                RoundedRectangle(cornerRadius: max(1, w * 0.015))
                    .fill(Color.white.opacity(0.3))
                    .frame(width: w * 0.5, height: h * 0.08)
                    .offset(x: w * 0.25, y: h * 0.89)
            }
            .frame(width: w, height: h)
            .clipped()
        }
    }
}

/// The pretend desktop as the lid effect would show it for `frame` (black where the fold reveals the panel).
struct LidEffectRender: View {
    let frame: LidEffectFrame

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                Color.black
                if frame.progress > 0 {
                    folded(size)
                } else {
                    PretendDesktop()
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .accessibilityElement()
        .accessibilityLabel("畫面效果預覽")
        .accessibilityValue(L10n.percent(frame.progress))
    }

    private func folded(_ size: CGSize) -> some View {
        ZStack {
            PretendDesktop()
            ZStack {
                ForEach(Array(frame.blurLayers.enumerated()), id: \.offset) { _, layer in
                    PretendDesktop()
                        .compositingGroup()             // blur the whole picture, not each shape in its own bounds
                        .blur(radius: layer.radiusFraction * size.width, opaque: true)
                        .mask(Self.topMask(start: layer.maskStart, end: layer.maskEnd))
                }
            }
            .compositingGroup()
            .opacity(frame.blurOpacity)
            shade(size)
        }
        .mask(Self.feather(frame.featherFraction))
        .projectionEffect(ProjectionTransform(LidEffectPreviewMath.transform(tiltDegrees: frame.tiltDegrees, size: size)))
    }

    private func shade(_ size: CGSize) -> some View {
        ZStack {
            RadialGradient(colors: [.black.opacity(0.73), .clear], center: .topLeading, startRadius: 0,
                           endRadius: size.width * 0.6)
            RadialGradient(colors: [.black.opacity(0.73), .clear], center: .topTrailing, startRadius: 0,
                           endRadius: size.width * 0.6)
            LinearGradient(colors: [.black.opacity(0.4), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.5))
        }
        .opacity(frame.shadeOpacity)
        .allowsHitTesting(false)
    }

    /// Opaque from the top down to `start`, transparent from `end`.
    static func topMask(start: Double, end: Double) -> LinearGradient {
        let s = min(max(start, 0), 1), e = min(max(end, s + 0.001), 1)
        return LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: s),
                                      .init(color: .clear, location: e)],
                              startPoint: .top, endPoint: .bottom)
    }

    /// Top-edge feather: transparent at the top edge, opaque from `fraction` down.
    static func feather(_ fraction: Double) -> LinearGradient {
        let f = min(max(fraction, 0), 0.9)
        guard f > 0.001 else { return LinearGradient(colors: [.black, .black], startPoint: .top, endPoint: .bottom) }
        return LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: f)],
                              startPoint: .top, endPoint: .bottom)
    }
}

/// A front view of a MacBook whose screen shows `frame`.
struct LaptopIllustration: View {
    let frame: LidEffectFrame
    var screenWidth: CGFloat = 260

    var body: some View {
        let screenHeight = screenWidth * 10 / 16
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: screenWidth * 0.035)
                    .fill(Color(white: 0.12))
                    .overlay(RoundedRectangle(cornerRadius: screenWidth * 0.035).strokeBorder(Color(white: 0.45), lineWidth: 1))
                LidEffectRender(frame: frame)
                    .frame(width: screenWidth, height: screenHeight)
                    .clipShape(RoundedRectangle(cornerRadius: screenWidth * 0.012))
            }
            .frame(width: screenWidth + screenWidth * 0.05, height: screenHeight + screenWidth * 0.05)
            UnevenRoundedRectangle(topLeadingRadius: 2, bottomLeadingRadius: screenWidth * 0.03,
                                   bottomTrailingRadius: screenWidth * 0.03, topTrailingRadius: 2)
                .fill(LinearGradient(colors: [Color(white: 0.78), Color(white: 0.55)], startPoint: .top, endPoint: .bottom))
                .overlay(alignment: .top) {
                    UnevenRoundedRectangle(bottomLeadingRadius: 3, bottomTrailingRadius: 3)
                        .fill(Color(white: 0.45))
                        .frame(width: screenWidth * 0.16, height: screenWidth * 0.012)
                }
                .frame(width: screenWidth * 1.18, height: screenWidth * 0.035)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The preview card: angle readout and laptop, a drag slider, 跟著我的蓋子 and ▶ 播放預覽.
struct LidEffectPreviewCard: View {
    let settings: LidEffectsSettings
    /// Live hinge angle (nil while the lid sensor is not reading).
    let liveAngle: Double?
    let sensorAvailable: Bool
    let onPlay: () -> Void

    // CLT: no @State macro; local state is a State value stored in a `let`.
    /// Dragged angle; nil = not dragged yet.
    private let dragAngle = State<Double?>(initialValue: nil)
    /// 跟著我的蓋子; nil = automatic (on while a live angle is known).
    private let followChoice = State<Bool?>(initialValue: nil)
    private let playStart = State<Date?>(initialValue: nil)

    init(settings: LidEffectsSettings, liveAngle: Double?, sensorAvailable: Bool, onPlay: @escaping () -> Void) {
        self.settings = settings
        self.liveAngle = liveAngle
        self.sensorAvailable = sensorAvailable
        self.onPlay = onPlay
    }

    private var following: Bool { followChoice.wrappedValue ?? (liveAngle != nil) }

    private var restingAngle: Double {
        if following, let liveAngle { return liveAngle }
        return dragAngle.wrappedValue ?? liveAngle ?? LidEffectsUILogic.defaultPreviewAngle
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: playStart.wrappedValue == nil)) { context in
            let p = playStart.wrappedValue.flatMap { LidEffectPreviewMath.playback(elapsed: context.date.timeIntervalSince($0)) }
            let angle = p.map { LidEffectPreviewMath.angle(forProgress: $0, engageAngle: settings.engageAngle) } ?? restingAngle
            let frame = p.map { LidEffectPreviewMath.frame(i: LidEffectPreviewMath.smoothstep($0), settings: settings) }
                ?? LidEffectPreviewMath.frame(angle: angle, settings: settings)
            content(angle: angle, frame: frame, playing: p != nil)
        }
    }

    private func content(angle: Double, frame: LidEffectFrame, playing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: L10n.degrees(angle))
                        .font(.system(size: 30, weight: .semibold))
                        .monospacedDigit()
                        .accessibilityLabel(Text(verbatim: "預覽角度 \(L10n.degrees(angle))"))
                    Text(verbatim: Self.caption(playing: playing, following: following, live: liveAngle != nil))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 104, alignment: .leading)
                LaptopIllustration(frame: frame, screenWidth: 250)
                    .frame(maxWidth: .infinity)
            }
            Slider(value: Binding(get: { angle }, set: { v in
                dragAngle.wrappedValue = SliderMath.quantize(v, step: 1, in: LidEffectsUILogic.previewAngleRange)
                followChoice.wrappedValue = false
            }), in: LidEffectsUILogic.previewAngleRange)
            .labelsHidden()
            .disabled(playing)
            .accessibilityLabel("預覽角度")
            .accessibilityValue(L10n.degrees(angle))
            HStack(spacing: 10) {
                Toggle("跟著我的蓋子", isOn: Binding(get: { following }, set: { on in
                    if !on && following { dragAngle.wrappedValue = angle }      // stay at the angle shown now
                    followChoice.wrappedValue = on
                }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!sensorAvailable || playing)
                Spacer(minLength: 6)
                Text("拖曳滑桿預覽，或讓預覽跟著蓋子")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Button {
                    play()
                } label: {
                    Label("播放預覽", systemImage: "play.fill")
                }
                .controlSize(.small)
                .disabled(playing || settings.style == .none)
            }
        }
        .padding(.vertical, 4)
    }

    private func play() {
        let started = Date()
        playStart.wrappedValue = started
        onPlay()
        let state = playStart
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((LidEffectPreviewMath.playDuration + 0.05) * 1e9))
            if state.wrappedValue == started { state.wrappedValue = nil }
        }
    }

    static func caption(playing: Bool, following: Bool, live: Bool) -> String {
        if playing { return "播放預覽中…" }
        if following { return live ? "跟著目前的蓋子角度" : "讀不到蓋子角度" }
        return "拖曳下方滑桿"
    }
}

/// One style card: thumbnail, name, blurb and a check circle.
struct LidEffectStyleCard: View {
    let style: LidEffectStyle
    let settings: LidEffectsSettings
    let selected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                LidEffectRender(frame: LidEffectPreviewMath.frame(i: 0.62, settings: settings, style: style))
                    .frame(height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: L10n.lidEffectStyle(style)).font(.headline)
                    Spacer(minLength: 2)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                }
                Text(verbatim: L10n.lidEffectStyleDescription(style))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 9)
                .fill(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.lidEffectStyle(style))
        .accessibilityHint(L10n.lidEffectStyleDescription(style))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
