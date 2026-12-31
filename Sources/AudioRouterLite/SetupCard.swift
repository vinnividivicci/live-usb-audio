// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import AudioRouterKit
import SwiftUI

/// The automatic setup: test sounds, a moment of silence, a few seconds of singing.
struct SetupCard: View {
    @Environment(AppModel.self) private var model
    let step: SetupStep

    var body: some View {
        GroupBox {
            HStack(alignment: .center, spacing: 28) {
                VStack(spacing: 8) {
                    SoundDiscView(disc: model.disc)
                    SoundDiscLegend(disc: model.disc)
                }
                VStack(alignment: .leading, spacing: 14) {
                    Text(title).font(.title.weight(.semibold))
                    Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let progress { ProgressView(value: progress) }
                    if !model.findings.isEmpty { FindingsList(findings: model.findings) }
                    if case .done = step, let run = model.lastDelay { DelayBar(parts: DelayBar.parts(run), total: run.total ?? 0, estimated: run.estimated) }
                    if case .done = step, let f = model.fasterOutput {
                        HStack {
                            Text(String(format: "%@ is %.0f ms faster.", f.name, f.saves * 1000))
                            Button("Use It for Voice and Music") { model.useFasterOutput() }
                        }
                    }
                    HStack { buttons }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(20)
        }
    }

    private var progress: Double? {
        switch step {
        case .quiet(let p), .singing(let p): return p
        default: return nil
        }
    }

    private var title: String {
        switch step {
        case .none, .intro: return "Automatic Setup"
        case .checking: return "Listening to your room"
        case .starting: return "Starting…"
        case .quiet: return "Stay silent"
        case .singing: return "Now sing, at full voice"
        case .done: return "Ready to sing"
        case .failed: return "Let's try that again"
        }
    }

    private var detail: String {
        switch step {
        case .none, .intro:
            let r = model.routes.first
            guard let mic = model.device(for: r?.input, input: true) else { return "Plug in the USB interface with your microphone. It is picked up by itself." }
            guard let tv = model.device(for: r?.output, input: false) else { return "Connect the TV by HDMI. It is picked up by itself." }
            return "Microphone: \(mic.name)\nTV: \(tv.name)\n\nPause the music, take off any headphones, and hold the mic as you would to sing. The app plays short test sounds on every output, listens with every mic, then asks you to sing. It takes about 30 seconds."
        case .checking(let name): return "Test sounds on \(name). The blue curve is what was sent, the orange one is what came back. The gap between them is the delay."
        case .starting: return "If macOS asks for the microphone, click Allow."
        case .quiet: return "Measuring the background noise."
        case .singing: return "Any song, as loud as you will really sing. Each ring is a moment of your voice. You won't hear it on the TV yet."
        case .done: return "Your voice is live, and starts by itself when you open the app. Sing and watch the orange rim reach the white mark: that is the level of loud music."
        case .failed(let why, _): return why
        }
    }

    @ViewBuilder private var buttons: some View {
        switch step {
        case .none, .intro:
            Button("Skip") { model.skipSetup() }
            start("Start Setup")
        case .failed(_, let canContinue):
            Button("Skip") { model.skipSetup() }
            if canContinue { Button("Only Set My Voice Level") { model.listenToVoice() } }
            start("Try Again")
        case .checking, .starting, .quiet, .singing:
            Button("Cancel") { model.skipSetup() }
        case .done:
            Button("Done") { model.closeSetup() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }

    private func start(_ title: String) -> some View {
        Button(title) { model.startSetup() }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.karaokeReady)
    }
}

struct FindingsList: View {
    let findings: [Finding]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            ForEach(findings) { f in
                GridRow {
                    Image(systemName: f.icon).foregroundStyle(f.good ? Color.accentColor : .orange).frame(width: 20)
                    Text(f.title).foregroundStyle(.secondary).lineLimit(1)
                    Text(f.value).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.callout)
    }
}

/// The delay as a length: what each stage adds, against the points where singers start to mind.
struct DelayBar: View {
    let parts: [DelayDoctor.Part]
    let total: Double
    var estimated = false
    var scale = 0.0
    var title: String?

    static func parts(_ r: DelayRun) -> [DelayDoctor.Part] {
        [.init(name: "Mac", seconds: min(r.mac, r.total ?? r.mac)), .init(name: "TV, speakers, mic and air", seconds: r.outside ?? 0)]
    }

    private static func color(_ name: String) -> Color {
        switch name {
        case "Mac": return .cyan
        case "Microphone": return .purple
        case "Sound bar": return .orange
        default: return .indigo
        }
    }

    var body: some View {
        let full = max(scale, total * 1.05, 0.06)
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(title ?? "Your voice reaches the room after").foregroundStyle(.secondary)
                Text(String(format: estimated ? "about %.0f ms" : "%.0f ms", total * 1000)).fontWeight(.semibold).monospacedDigit()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.07))
                    HStack(spacing: 1) {
                        ForEach(parts) { Rectangle().fill(Self.color($0.name)).frame(width: max(geo.size.width * $0.seconds / full - 1, 1)) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    ForEach([0.03, 0.05], id: \.self) { t in
                        Rectangle().fill(.primary).frame(width: 1.5).offset(x: geo.size.width * t / full)
                    }
                }
            }
            .frame(height: 16)
            HStack(spacing: 12) {
                ForEach(parts) { p in
                    HStack(spacing: 4) {
                        Circle().fill(Self.color(p.name)).frame(width: 7, height: 7)
                        Text(String(format: "%@ %.0f", p.name, p.seconds * 1000))
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            Text("Lines: 30 ms is fine for karaoke, over 50 ms is distracting.").font(.caption).foregroundStyle(.tertiary)
        }
    }
}
