import AppKit
import SwiftUI

// MARK: - Phase

/// Voice interaction phase rendered by the HUD voice visuals.
public enum VoicePhase: String, Sendable, Equatable {
    case idle
    case listening
    case thinking
    case speaking

    /// Phase implied by a HUD status line, for callers that only pass text.
    public static func inferred(from text: String) -> VoicePhase {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return .idle }
        if lower.hasPrefix("listening") { return .listening }
        if lower.hasPrefix("thinking") { return .thinking }
        let idleLines = ["pearl standing by", "microphone unavailable", "aborted", "action cancelled"]
        if idleLines.contains(where: { lower.hasPrefix($0) }) { return .idle }
        return .speaking
    }
}

// MARK: - Palette

/// Accent-derived palette: the accent hue plus neighbours at +25, -25 and +50 degrees with varied brightness.
public enum VoicePalette {
    public static func colors(for accent: NSColor) -> [NSColor] {
        let base = accent.usingColorSpace(.sRGB) ?? accent
        var hue: CGFloat = 0
        var sat: CGFloat = 0
        var bri: CGFloat = 0
        var alpha: CGFloat = 0
        base.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
        let saturation = min(0.95, max(0.45, sat))
        let variants: [(shift: CGFloat, brightness: CGFloat)] = [
            (0, 1.0), (25, 0.92), (-25, 1.06), (50, 0.85)
        ]
        return variants.map { variant in
            var h = (hue + variant.shift / 360).truncatingRemainder(dividingBy: 1)
            if h < 0 { h += 1 }
            let b = min(1, max(0.35, bri * variant.brightness))
            return NSColor(hue: h, saturation: saturation, brightness: b, alpha: 1)
        }
    }
}

// MARK: - State

/// Observable state the voice visuals render from. Driven by `HUDView` / `HUDPanel` on the main actor.
@MainActor
public final class VoiceVisualState: ObservableObject {
    @Published public var phase: VoicePhase = .idle {
        didSet {
            if phase != .listening { level = 0 }
            settleTask?.cancel()
            settled = false
            if phase == .idle {
                // The orb stops its timeline once the idle transition has had time to finish.
                settleTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { return }
                    self?.settled = true
                }
            }
        }
    }

    /// Smoothed activity level, 0...1. Fed by `setLevel(_:)` while listening.
    @Published public private(set) var level: Double = 0

    /// True once the phase has been idle long enough for the transition to finish.
    @Published public private(set) var settled: Bool = true

    @Published public var style: VoiceVisualStyle = PearlAppearance.defaultVoiceVisualStyle
    @Published public var palette: [NSColor] = VoicePalette.colors(for: PearlAppearance.defaultAccent.color)

    /// Capsule frame in the hosting view's coordinates (used by the edge glow and the orb clip).
    @Published public var capsuleRect: CGRect = .zero
    @Published public var capsuleCornerRadius: CGFloat = 24

    /// Indicator slot in the hosting view's coordinates (used by orb, blob, and bars). `.zero` hides it.
    @Published public var slotRect: CGRect = .zero

    private var settleTask: Task<Void, Never>?

    /// Feeds a raw level sample. Attack is fast and release slow, so the visuals breathe instead of flickering.
    public func setLevel(_ sample: Double) {
        let target = sample.isFinite ? min(max(sample, 0), 1) : 0
        let rate = target > level ? 0.6 : 0.14
        level += (target - level) * rate
    }
}

// MARK: - Root view

/// SwiftUI host for the voice visuals. Hosted in `HUDView` inside the capsule.
///
/// 60 fps through `TimelineView`. The orb stays visible while idle and pauses once settled; the other
/// styles fade out while idle. Reduce Motion freezes the geometry and keeps only color and brightness
/// changes; Reduce Transparency drops blur.
public struct VoiceAuraRootView: View {
    @ObservedObject public var state: VoiceVisualState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var orbClock = OrbClock()

    public init(state: VoiceVisualState) {
        self.state = state
    }

    public var body: some View {
        let motion: Double = reduceMotion ? 0 : 1
        let isOrb = state.style == .orb
        let idleStill = state.phase == .idle && (!isOrb || state.settled)
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || idleStill)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let colors = state.palette.map { Color(nsColor: $0) }
            let clock = orbClock
            let _ = clock.advance(now: t, target: OrbMotion(phase: state.phase, t: t, level: state.level, motion: motion))
            ZStack(alignment: .topLeading) {
                switch state.style {
                case .aura:
                    AuraRing(
                        t: t,
                        phase: state.phase,
                        level: state.level,
                        colors: colors,
                        rect: state.capsuleRect,
                        radius: state.capsuleCornerRadius,
                        motion: motion,
                        reduceTransparency: reduceTransparency
                    )
                case .orb:
                    OrbShape(
                        t: t,
                        phase: state.phase,
                        level: state.level,
                        palette: state.palette,
                        rect: state.capsuleRect,
                        radius: state.capsuleCornerRadius,
                        slot: state.slotRect,
                        motion: motion,
                        reduceTransparency: reduceTransparency,
                        clock: clock
                    )
                case .blob:
                    BlobShape(t: t, phase: state.phase, level: state.level, colors: colors, slot: state.slotRect, motion: motion, reduceTransparency: reduceTransparency)
                case .bars:
                    BarsShape(t: t, phase: state.phase, level: state.level, colors: colors, slot: state.slotRect, motion: motion)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .opacity(state.phase == .idle && !isOrb ? 0 : 1)
        .animation(.easeInOut(duration: 0.45), value: state.phase)
        .allowsHitTesting(false)
    }
}

// MARK: - Shared math

private enum VoiceMath {
    /// Overall activity 0...1 for a phase. Listening follows the level; thinking breathes; speaking pulses.
    static func activity(phase: VoicePhase, t: Double, level: Double) -> Double {
        switch phase {
        case .idle:
            return 0
        case .listening:
            return level
        case .thinking:
            return 0.3 + 0.2 * (0.5 + 0.5 * sin(t * 2 * .pi / 3.2))
        case .speaking:
            return min(1, 0.3 + 0.4 * (0.5 + 0.5 * sin(t * 2 * .pi / 1.2)) + 0.2 * level)
        }
    }
}

// MARK: - Aura (edge glow)

private struct AuraParameters {
    let intensity: Double
    let width: CGFloat
    let angle: Double

    init(phase: VoicePhase, t: Double, level: Double, motion: Double) {
        let drift = sin(t * 0.37) * 18 * motion
        switch phase {
        case .idle:
            intensity = 0
            width = 8
            angle = 0
        case .listening:
            intensity = 0.35 + 0.6 * level
            width = CGFloat(7 + 6 * level)
            angle = t * 12 * motion + drift
        case .thinking:
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 3.2)
            intensity = 0.4 + 0.3 * breath
            width = CGFloat(9 + 1.5 * breath)
            angle = t * 30 * motion
        case .speaking:
            let pulse = 0.5 + 0.5 * sin(t * 2 * .pi / 1.2)
            intensity = 0.5 + 0.3 * pulse + 0.2 * level
            width = CGFloat(8 + 4 * pulse + 4 * level)
            angle = t * 20 * motion + drift
        }
    }
}

private struct AuraRing: View {
    let t: Double
    let phase: VoicePhase
    let level: Double
    let colors: [Color]
    let rect: CGRect
    let radius: CGFloat
    let motion: Double
    let reduceTransparency: Bool

    var body: some View {
        let parameters = AuraParameters(phase: phase, t: t, level: level, motion: motion)
        let band = parameters.width
        let outer = rect.insetBy(dx: -band, dy: -band)
        let ringColors = colors.isEmpty ? [Color.gray] : colors + [colors[0]]
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: radius + band, style: .continuous)
                .strokeBorder(
                    AngularGradient(
                        colors: ringColors,
                        center: .center,
                        startAngle: .degrees(parameters.angle),
                        endAngle: .degrees(parameters.angle + 360)
                    ),
                    lineWidth: band
                )
                .frame(width: outer.width, height: outer.height)
                .blur(radius: reduceTransparency ? 0 : 7)
                .opacity(parameters.intensity)
                .position(x: outer.midX, y: outer.midY)

            // Speaking: a flowing wave along the bottom edge, pulsing with the level.
            if phase == .speaking && motion > 0 && !colors.isEmpty {
                let pulse = 0.5 + 0.5 * sin(t * 2 * .pi / 1.2)
                let x0 = 0.25 + 0.2 * sin(t * 0.9)
                let x1 = 0.75 + 0.2 * cos(t * 0.7)
                Ellipse()
                    .fill(LinearGradient(
                        colors: colors,
                        startPoint: UnitPoint(x: x0, y: 0.5),
                        endPoint: UnitPoint(x: x1, y: 0.5)
                    ))
                    .frame(width: rect.width * 0.9, height: 14 + 10 * pulse)
                    .blur(radius: reduceTransparency ? 0 : 9)
                    .opacity(0.35 + 0.35 * level + 0.2 * pulse)
                    .position(x: rect.midX, y: rect.maxY + 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Orb motion

/// Per-frame parameters for the orb, derived from phase, time, smoothed level and Reduce Motion.
fileprivate struct OrbMotion {
    let scale: Double
    let speed: Double
    let driftAmp: Double
    let ripple: Double
    let satMul: Double
    let briMul: Double
    /// Target hue rotation rate in degrees per second; `OrbClock` eases toward it.
    let hueRate: Double
    let haloOpacity: Double
    let haloScale: Double
    let specular: Double

    /// `motion` is 1 normally and 0 under Reduce Motion, which freezes geometry and hue rotation.
    init(phase: VoicePhase, t: Double, level: Double, motion: Double) {
        let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 1.6)
        let pulse = 0.5 + 0.5 * sin(t * 2 * .pi / 1.2)
        let moving = motion > 0
        switch phase {
        case .idle:
            scale = 0.9
            speed = 0.25
            driftAmp = 0.05 * motion
            ripple = 0
            satMul = 0.55
            briMul = 0.75
            hueRate = 0
            haloOpacity = 0.10
            haloScale = 1
            specular = 0.32
        case .listening:
            scale = moving ? 1 + 0.18 * level : 1
            speed = 1.5
            driftAmp = 0.10 * motion
            ripple = 0
            satMul = 1
            briMul = 0.95 + 0.05 * level
            hueRate = 0
            haloOpacity = 0.22 + 0.45 * level
            haloScale = 1 + 0.15 * level * motion
            specular = 0.5
        case .thinking:
            scale = moving ? 0.96 + 0.08 * breath : 1
            speed = 0.8
            driftAmp = 0.07 * motion
            ripple = 0
            satMul = 0.9
            briMul = 0.9
            hueRate = moving ? 60 : 0
            haloOpacity = 0.18 + 0.12 * breath
            haloScale = 1 + 0.05 * breath * motion
            specular = 0.45
        case .speaking:
            scale = moving ? 1 + 0.12 * level : 1
            speed = 1.6
            driftAmp = 0.09 * motion
            ripple = 0.03 * motion
            satMul = 1
            briMul = 1
            hueRate = 0
            haloOpacity = 0.25 + 0.2 * pulse + 0.1 * level
            haloScale = 1 + 0.08 * pulse * motion
            specular = 0.5
        }
    }
}

/// Accumulated orb clock. Speed, drift amplitude, ripple and hue rate ease toward their phase targets
/// (time constant about 0.13 s, roughly 0.4 s to settle), and the drift and hue positions integrate them,
/// so a phase change never jumps the mesh or the hue. Not published: it is advanced from the timeline.
@MainActor
fileprivate final class OrbClock {
    private(set) var driftTime: Double = 0
    private(set) var speed: Double = 0.25
    private(set) var driftAmp: Double = 0.05
    private(set) var ripple: Double = 0
    private(set) var hue: Double = 0
    private(set) var hueRate: Double = 0
    private var last: Double?

    @discardableResult
    func advance(now: Double, target: OrbMotion) -> Bool {
        guard let previous = last else {
            last = now
            return false
        }
        last = now
        let dt = min(max(now - previous, 0), 0.1)
        let k = 1 - exp(-dt / 0.13)
        speed += (target.speed - speed) * k
        driftAmp += (target.driftAmp - driftAmp) * k
        ripple += (target.ripple - ripple) * k
        hueRate += (target.hueRate - hueRate) * k
        driftTime += dt * speed
        hue = (hue + dt * hueRate).truncatingRemainder(dividingBy: 360)
        return true
    }
}

// MARK: - Orb

/// Glossy sphere: outer halo, accent-hued mesh body, inner depth, specular highlight and a thin rim.
/// Everything is clipped to the capsule so nothing glows outside the HUD.
private struct OrbShape: View {
    let t: Double
    let phase: VoicePhase
    let level: Double
    let palette: [NSColor]
    let rect: CGRect
    let radius: CGFloat
    let slot: CGRect
    let motion: Double
    let reduceTransparency: Bool
    let clock: OrbClock

    /// Four hue offsets from the accent, in degrees.
    private static let hueOffsets: [Double] = [-30, -10, 15, 35]
    private static let satBase: [Double] = [0.9, 0.8, 0.7, 0.85]
    private static let briBase: [Double] = [1.0, 0.9, 0.75, 0.95]
    /// Which of the four colors each of the nine mesh control points uses (row-major).
    private static let meshMap: [Int] = [0, 1, 2, 3, 1, 0, 2, 3, 1]

    var body: some View {
        if slot.width >= 2, slot.height >= 2, rect.width > 0, rect.height > 0 {
            let m = OrbMotion(phase: phase, t: t, level: level, motion: motion)
            let accent = Self.accentHue(palette)
            let accentColor = Color(nsColor: palette.first ?? .systemOrange)
            let d = min(slot.width, slot.height)
            let quad = Self.quadColors(m, accent: accent, hueShift: clock.hue)
            let meshColors = Self.meshMap.map { quad[$0] }
            let points = Self.meshPoints(clock: clock)

            ZStack {
                halo(d: d, m: m, color: accentColor)
                sphere(d: d, m: m, points: points, colors: meshColors)
                Circle()
                    .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                    .frame(width: d, height: d)
            }
            .frame(width: d * 1.5, height: d * 1.5)
            .drawingGroup()
            .position(x: slot.midX, y: slot.midY)
            .mask {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }

    @ViewBuilder
    private func halo(d: CGFloat, m: OrbMotion, color: Color) -> some View {
        if reduceTransparency {
            Circle()
                .fill(RadialGradient(colors: [color, color.opacity(0)], center: .center, startRadius: d * 0.4, endRadius: d * 0.625))
                .frame(width: d * 1.25, height: d * 1.25)
                .opacity(m.haloOpacity)
                .scaleEffect(m.haloScale)
        } else {
            Circle()
                .fill(color)
                .frame(width: d * 1.25, height: d * 1.25)
                .blur(radius: 8)
                .opacity(m.haloOpacity)
                .scaleEffect(m.haloScale)
        }
    }

    private func sphere(d: CGFloat, m: OrbMotion, points: [SIMD2<Float>], colors: [Color]) -> some View {
        ZStack {
            MeshGradient(width: 3, height: 3, points: points, colors: colors)
            // Inner depth: clear at the center, darkening toward the edge.
            Circle()
                .fill(RadialGradient(
                    gradient: Gradient(colors: [Color.clear, Color.black.opacity(0.35)]),
                    center: .center,
                    startRadius: 0,
                    endRadius: d / 2
                ))
            // Specular highlight, top-left.
            Ellipse()
                .fill(Color.white.opacity(m.specular))
                .frame(width: d * 0.42, height: d * 0.24)
                .rotationEffect(.degrees(-24))
                .offset(x: -d * 0.17, y: -d * 0.2)
                .blur(radius: reduceTransparency ? 0 : 3)
        }
        .frame(width: d, height: d)
        .clipShape(Circle())
        .scaleEffect(m.scale)
    }

    /// Nine mesh control points. Corners stay put; edge and center points drift on Lissajous paths
    /// with periods of 5 to 9 seconds, and speaking adds a ripple along the rows. All positions come from
    /// the accumulated clock, so speed changes are continuous.
    private static func meshPoints(clock: OrbClock) -> [SIMD2<Float>] {
        var points: [SIMD2<Float>] = []
        points.reserveCapacity(9)
        for k in 0..<9 {
            let row = k / 3
            let col = k % 3
            var x = Double(col) * 0.5
            var y = Double(row) * 0.5
            if row == 1 || col == 1 {
                let periodX = 5.0 + Double(k % 5)
                let periodY = 9.0 - Double((k + 2) % 5)
                x += clock.driftAmp * sin(2 * .pi * clock.driftTime / periodX + Double(k) * 1.3)
                y += clock.driftAmp * cos(2 * .pi * clock.driftTime / periodY + Double(k) * 0.9)
                if clock.ripple > 0 {
                    y += clock.ripple * sin(clock.driftTime * 6 + Double(col) * 2.1)
                }
            }
            points.append(SIMD2<Float>(Float(x), Float(y)))
        }
        return points
    }

    /// Accent hue in degrees and a chroma factor (0 for graphite, 1 for saturated accents).
    private static func accentHue(_ palette: [NSColor]) -> (hue: Double, chroma: Double) {
        guard let first = palette.first, let color = first.usingColorSpace(.sRGB) else { return (30, 1) }
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return (Double(h) * 360, min(1, Double(s) / 0.5))
    }

    private static func quadColors(_ m: OrbMotion, accent: (hue: Double, chroma: Double), hueShift: Double) -> [Color] {
        (0..<4).map { i in
            var hue = (accent.hue + hueOffsets[i] + hueShift).truncatingRemainder(dividingBy: 360)
            if hue < 0 { hue += 360 }
            let sat = min(1, max(0, satBase[i] * m.satMul * accent.chroma))
            let bri = min(1, max(0, briBase[i] * m.briMul))
            return Color(hue: hue / 360, saturation: sat, brightness: bri)
        }
    }
}

// MARK: - Blob

private struct BlobShape: View {
    let t: Double
    let phase: VoicePhase
    let level: Double
    let colors: [Color]
    let slot: CGRect
    let motion: Double
    let reduceTransparency: Bool

    var body: some View {
        let amp = VoiceMath.activity(phase: phase, t: t, level: level)
        let silhouette = BlobSilhouette(t: t, amp: amp, motion: motion, colors: colors)
        ZStack {
            silhouette
            // Sphere shading, masked to the blob silhouette.
            ZStack {
                Rectangle()
                    .fill(RadialGradient(
                        colors: [Color.white.opacity(0.30), Color.clear, Color.black.opacity(0.30)],
                        center: UnitPoint(x: 0.35, y: 0.3),
                        startRadius: 0,
                        endRadius: max(slot.width, slot.height) * 0.7
                    ))
                Ellipse()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: slot.width * 0.3, height: slot.height * 0.2)
                    .offset(x: -slot.width * 0.16, y: -slot.height * 0.22)
                    .blur(radius: reduceTransparency ? 0 : 2)
            }
            .mask(silhouette)
        }
        .frame(width: slot.width, height: slot.height)
        .position(x: slot.midX, y: slot.midY)
    }
}

private struct BlobSilhouette: View {
    let t: Double
    let amp: Double
    let motion: Double
    let colors: [Color]

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let base = min(size.width, size.height) * 0.22
            context.drawLayer { layer in
                // Blur then threshold merges the overlapping circles into one organic silhouette.
                layer.addFilter(.blur(radius: 2.5))
                layer.addFilter(.alphaThreshold(min: 0.45))
                for i in 0..<5 {
                    let angle = Double(i) / 5.0 * 2.0 * .pi + t * 0.7 * motion
                    let spread = base * CGFloat(0.35 + 0.35 * amp)
                    let cx = center.x + CGFloat(cos(angle)) * spread
                    let cy = center.y + CGFloat(sin(angle * 1.3)) * spread * 0.8
                    let wobble = CGFloat(sin(t * 1.9 + Double(i) * 1.7)) * 0.12 * CGFloat(motion)
                    let r = base * (0.62 + CGFloat(0.3 * amp) + wobble)
                    let rect = CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r)
                    let color = colors.isEmpty ? Color.gray : colors[i % colors.count]
                    layer.fill(Path(ellipseIn: rect), with: .color(color))
                }
            }
        }
    }
}

// MARK: - Bars

private struct BarsShape: View {
    let t: Double
    let phase: VoicePhase
    let level: Double
    let colors: [Color]
    let slot: CGRect
    let motion: Double

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<5, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(LinearGradient(
                        colors: colors.isEmpty ? [Color.gray] : colors,
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                    .frame(width: 3, height: slot.height * CGFloat(fraction(index: index)))
            }
        }
        .frame(width: slot.width, height: slot.height)
        .position(x: slot.midX, y: slot.midY)
    }

    /// Bar height as a fraction of the slot. Center bars are weighted higher.
    private func fraction(index: Int) -> Double {
        let weight = 1.0 - 0.28 * abs(Double(index) - 2.0)
        switch phase {
        case .idle:
            return 0.2
        case .listening:
            let jitter = 0.05 * sin(t * 7 + Double(index)) * motion
            return min(1, max(0.14, (0.1 + 0.9 * level) * weight + jitter))
        case .thinking:
            let wave = motion > 0 ? (sin(t * 4 - Double(index) * 0.65) + 1) / 2 : 0.5
            return min(1, 0.25 + 0.6 * wave * weight)
        case .speaking:
            let wave = motion > 0 ? (sin(t * 6 - Double(index) * 0.9) + 1) / 2 : 0.5
            return min(1, max(0.2, (0.3 + 0.4 * level) * wave * weight + 0.2))
        }
    }
}
