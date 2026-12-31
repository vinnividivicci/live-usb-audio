// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import AudioRouterKit
import CoreGraphics
import SwiftUI

/// Everything on the disc is measured sound. The angle is pitch (low to high, clockwise from the top) and the
/// distance from the center is time. A sweep therefore draws a curve, and its echo draws the same curve
/// further out: the gap is the delay.
struct EchoFrame: Sendable {
    static let columns = 160
    let sent: [Float]
    let heard: [Float]
    let delay: Double?
    /// Time at the edge, seconds.
    let span: Double
    let output: String
    let mic: String

    init(_ s: SoundCheck.Shot) {
        let span = (s.delay ?? 0) > 0.11 ? 0.4 : 0.2
        // One turn covers just the sweep (0.8 to 6 kHz), so it draws a full spiral.
        let sp = SoundSpectrum(range: 700...6500)
        func layer(_ x: [Float]) -> [Float] {
            let c = sp.columns(x, rate: s.rate, seconds: span, count: Self.columns)
            let top = max(c.reduce(-120) { max($0, $1.max() ?? -120) }, -100)
            return c.flatMap { $0.map { min(max(($0 - top + 26) / 26, 0), 1) } }
        }
        sent = layer(RoundTripProbe.chirp(rate: s.rate, amplitude: 1))
        // Nothing recognised: show the noise it recorded faintly.
        heard = layer(s.recording).map { s.delay == nil ? $0 * 0.3 : $0 }
        delay = s.delay
        self.span = span
        output = s.output
        mic = s.mic
    }
}

@MainActor
@Observable
final class SoundDisc {
    enum Mode { case idle, echo, voice }
    private(set) var mode = Mode.idle
    private(set) var image: CGImage?
    private(set) var echo: EchoFrame?
    private(set) var shownAt = Date.distantPast
    /// RMS in dBFS, smoothed.
    private(set) var beforeDB = -100.0
    private(set) var afterDB = -100.0
    private(set) var showsBefore = false

    @ObservationIgnored var visible: Bool { viewers > 0 }
    @ObservationIgnored var viewers = 0
    @ObservationIgnored private let renderer = DiscRenderer()
    @ObservationIgnored private let spectrum = SoundSpectrum()
    @ObservationIgnored private var history = [Float](repeating: 0, count: SoundDisc.voiceColumns * SoundSpectrum.bins)
    @ObservationIgnored private var top: Float = -60

    static let voiceColumns = 90

    func clear() {
        mode = .idle
        image = nil
        echo = nil
        history = [Float](repeating: 0, count: history.count)
        beforeDB = -100
        afterDB = -100
        top = -60
    }

    func show(_ f: EchoFrame) {
        mode = .echo
        echo = f
        shownAt = Date()
        image = renderer.render([(f.sent, .sent), (f.heard, .heard)], columns: EchoFrame.columns)
    }

    func push(before: [Float], after: [Float], rate: Double, showBefore: Bool) {
        if mode != .voice { clear(); mode = .voice }
        showsBefore = showBefore
        func db(_ x: ArraySlice<Float>) -> Double { 10 * log10(Double(x.reduce(0) { $0 + $1 * $1 }) / Double(x.count) + 1e-10) }
        beforeDB += 0.35 * (db(before.suffix(1600)) - beforeDB)
        afterDB += 0.35 * (db(after.suffix(1600)) - afterDB)
        let col = spectrum.column((showBefore ? before : after)[...], rate: rate)
        // The untreated voice is far too quiet to see on a fixed scale; the finished one uses a fixed one.
        if showBefore { top = max(col.max() ?? -100, top - 0.08, -85) } else { top = -18 }
        let n = SoundSpectrum.bins
        history.removeLast(n)
        history.insert(contentsOf: col.map { min(max(($0 - top + 38) / 38, 0), 1) }, at: 0)
        image = renderer.render([(history, .voice)], columns: Self.voiceColumns)
    }
}

/// Bends a (time × pitch) grid into a disc.
final class DiscRenderer {
    enum Ink { case sent, heard, voice }
    static let size = 440
    /// Where the disc starts and ends, as fractions of half the size.
    static let inner = 0.24, outer = 0.88

    private var pixels: [(index: Int, radius: Float, angle: Float)] = []

    init() {
        let n = Self.size, c = Double(n) / 2
        for y in 0..<n {
            for x in 0..<n {
                let dx = Double(x) + 0.5 - c, dy = Double(y) + 0.5 - c
                let r = (dx * dx + dy * dy).squareRoot() / c
                guard r >= Self.inner, r < Self.outer else { continue }
                var a = atan2(dx, -dy) / (2 * .pi)
                if a < 0 { a += 1 }
                pixels.append((y * n + x, Float((r - Self.inner) / (Self.outer - Self.inner)), Float(a)))
            }
        }
    }

    func render(_ layers: [(grid: [Float], ink: Ink)], columns: Int) -> CGImage? {
        let n = Self.size, bins = SoundSpectrum.bins
        var out = [UInt8](repeating: 0, count: n * n * 4)
        for p in pixels {
            var r: Float = 0, g: Float = 0, b: Float = 0
            let t = p.radius * Float(columns - 1), a = p.angle * Float(bins - 1)
            let t0 = Int(t), a0 = Int(a), tf = t - Float(t0), af = a - Float(a0)
            let t1 = min(t0 + 1, columns - 1), a1 = min(a0 + 1, bins - 1)
            for l in layers {
                let v = l.grid.withUnsafeBufferPointer { q in
                    (q[t0 * bins + a0] * (1 - af) + q[t0 * bins + a1] * af) * (1 - tf) + (q[t1 * bins + a0] * (1 - af) + q[t1 * bins + a1] * af) * tf
                }
                guard v > 0.01 else { continue }
                let hot = v * v * v
                switch l.ink {
                case .sent: r += 0.15 * v; g += 0.75 * v; b += v
                case .heard: r += v; g += 0.45 * v + 0.35 * hot; b += 0.1 * v + 0.4 * hot
                case .voice:
                    // Low notes violet, high ones amber; fades as it travels outward.
                    let f = v * (1 - 0.65 * p.radius)
                    r += f * (0.55 + 0.45 * p.angle); g += f * (0.2 + 0.55 * p.angle) + 0.3 * hot * f; b += f * (1 - 0.8 * p.angle) + 0.2 * hot * f
                }
            }
            let i = p.index * 4
            r = min(r, 1); g = min(g, 1); b = min(b, 1)
            out[i] = UInt8(r * 255); out[i + 1] = UInt8(g * 255); out[i + 2] = UInt8(b * 255); out[i + 3] = UInt8(max(r, g, b) * 255)
        }
        guard let data = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: data, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }
}

struct SoundDiscView: View {
    let disc: SoundDisc
    var size: CGFloat = 340
    @Environment(\.accessibilityReduceMotion) private var still

    /// Playback on the disc is slower than the real thing, or nobody could follow it.
    private static let revealSeconds = 0.75
    static let musicDB = -14.0, rimLowest = -80.0

    var body: some View {
        TimelineView(.animation(paused: disc.mode != .echo)) { time in
            let t = still || disc.mode != .echo ? 1 : min(max(time.date.timeIntervalSince(disc.shownAt) / Self.revealSeconds, 0), 1)
            let shown = DiscRenderer.inner + (DiscRenderer.outer - DiscRenderer.inner) * t
            ZStack {
                Circle().fill(Color(red: 0.035, green: 0.04, blue: 0.075))
                if let image = disc.image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                        .mask(Circle().scale(shown))
                }
                Canvas { g, s in overlay(&g, s, reveal: t, shown: shown) }
                center
            }
        }
        .frame(width: size, height: size)
        .onAppear { disc.viewers += 1 }
        .onDisappear { disc.viewers -= 1 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary)
    }

    private var summary: String {
        switch disc.mode {
        case .idle: return "Sound disc"
        case .echo: return disc.echo?.delay.map { String(format: "Test sound came back after %.0f milliseconds", $0 * 1000) } ?? "Test sound not heard"
        case .voice: return String(format: "Voice %.0f decibels, sent out at %.0f", disc.beforeDB, disc.afterDB)
        }
    }

    @ViewBuilder private var center: some View {
        VStack(spacing: 0) {
            switch disc.mode {
            case .idle:
                Image(systemName: "waveform").font(.system(size: size * 0.07)).foregroundStyle(.white.opacity(0.6))
            case .echo:
                Text(disc.echo?.delay.map { String(format: "%.0f", $0 * 1000) } ?? "–").font(.system(size: size * 0.085, weight: .semibold).monospacedDigit())
                Text("ms").font(.system(size: size * 0.035)).opacity(0.7)
            case .voice:
                let v = disc.showsBefore ? disc.beforeDB : disc.afterDB
                Text(v < -90 ? "–" : String(format: "%.0f", v)).font(.system(size: size * 0.075, weight: .semibold).monospacedDigit())
                Text("dB").font(.system(size: size * 0.035)).opacity(0.7)
            }
        }
        .foregroundStyle(.white)
    }

    private func overlay(_ g: inout GraphicsContext, _ s: CGSize, reveal: Double, shown: Double) {
        let c = CGPoint(x: s.width / 2, y: s.height / 2), half = s.width / 2
        func ring(_ r: Double) -> Path { Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)) }
        func label(_ t: String, _ p: CGPoint, _ o: Double = 0.55) {
            g.draw(Text(t).font(.system(size: max(size * 0.03, 8))).foregroundStyle(.white.opacity(o)), at: p)
        }
        let span = DiscRenderer.outer - DiscRenderer.inner
        if disc.mode == .echo, let e = disc.echo {
            for k in 1...4 {
                let f = Double(k) / 4, r = (DiscRenderer.inner + span * f) * half
                g.stroke(ring(r), with: .color(.white.opacity(0.14)), lineWidth: 1)
                label(String(format: "%.0f ms", f * e.span * 1000), CGPoint(x: c.x - r * 0.7071, y: c.y + r * 0.7071))
            }
            if reveal < 1 { g.stroke(ring(shown * half), with: .color(.white.opacity(0.7)), lineWidth: 1.5) }
        } else {
            for (hz, name) in [(200.0, "200 Hz"), (500, "500"), (1000, "1k"), (2000, "2k"), (4000, "4k")] {
                let a = 2 * Double.pi * log(hz / SoundSpectrum.lowest) / log(SoundSpectrum.highest / SoundSpectrum.lowest)
                let d = CGPoint(x: sin(a), y: -cos(a))
                var p = Path()
                p.move(to: CGPoint(x: c.x + d.x * half * DiscRenderer.inner, y: c.y + d.y * half * DiscRenderer.inner))
                p.addLine(to: CGPoint(x: c.x + d.x * half * DiscRenderer.outer, y: c.y + d.y * half * DiscRenderer.outer))
                g.stroke(p, with: .color(.white.opacity(0.07)), lineWidth: 1)
                label(name, CGPoint(x: c.x + d.x * half * 0.8, y: c.y + d.y * half * 0.8), 0.4)
            }
        }
        g.stroke(ring(DiscRenderer.inner * half), with: .color(.white.opacity(0.2)), lineWidth: 1)
        guard disc.mode == .voice else { return }
        // Rim: how loud the mic is, how loud the voice leaves, and where the music sits.
        func angle(_ db: Double) -> Angle { .degrees(-90 + 360 * min(max((db - Self.rimLowest) / -Self.rimLowest, 0), 1)) }
        func arc(_ db: Double, _ r: Double, _ color: Color, _ w: Double) {
            guard db > Self.rimLowest else { return }
            var p = Path()
            p.addArc(center: c, radius: r * half, startAngle: .degrees(-90), endAngle: angle(db), clockwise: false)
            g.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: w * half, lineCap: .round))
        }
        arc(disc.beforeDB, 0.915, .cyan, 0.022)
        if !disc.showsBefore { arc(disc.afterDB, 0.96, .orange, 0.035) }
        let m = angle(Self.musicDB).radians
        var tick = Path()
        tick.move(to: CGPoint(x: c.x + cos(m) * half * 0.89, y: c.y + sin(m) * half * 0.89))
        tick.addLine(to: CGPoint(x: c.x + cos(m) * half * 0.995, y: c.y + sin(m) * half * 0.995))
        g.stroke(tick, with: .color(.white), lineWidth: 2)
    }
}

/// Explains the colors under the disc.
struct SoundDiscLegend: View {
    let disc: SoundDisc

    var body: some View {
        HStack(spacing: 14) {
            switch disc.mode {
            case .idle: Text(" ")
            case .echo:
                key(.cyan, "Sent")
                key(.orange, disc.echo.map { $0.delay == nil ? "Not heard" : "Heard by \($0.mic)" } ?? "")
            case .voice:
                key(.cyan, "Your mic")
                if !disc.showsBefore { key(.orange, "After the boost") }
                key(.white, "Music level")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func key(_ c: Color, _ t: String) -> some View {
        HStack(spacing: 5) { Circle().fill(c).stroke(.secondary.opacity(0.5), lineWidth: 0.5).frame(width: 8, height: 8); Text(t) }
    }
}
