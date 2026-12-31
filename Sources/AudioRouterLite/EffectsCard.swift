// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-31.
import AudioRouterKit
import SwiftUI

struct EffectsCard: View {
    @Environment(AppModel.self) private var model
    let route: Route

    private static let icons = ["circle.slash", "music.mic", "moon.stars", "arrow.triangle.2.circlepath", "person.2", "radio",
                                "tuningfork", "star", "person.3", "hare", "gearshape.2"]

    var body: some View {
        let e = route.effectSettings
        GroupBox("Voice Effects") {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 8)], spacing: 8) {
                    ForEach(VoiceEffect.allCases) { fx in chip(fx, on: e.effect == fx) }
                }
                Text(e.effect.help).foregroundStyle(.secondary)
                if e.effect != .none { strength(e) }
                if e.effect.usesKey { key(e) }
                if model.effectDelay > 0 {
                    Label(String(format: "Adds %.0f ms to your voice while it listens for the note.", max(model.effectDelay * 1000, 1)), systemImage: "timer")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if route.voice == nil {
                    Label("Run the automatic setup first. Effects work on the boosted voice.", systemImage: "info.circle").foregroundStyle(.orange)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func chip(_ fx: VoiceEffect, on: Bool) -> some View {
        Button { model.setEffect { $0.effect = fx } } label: {
            VStack(spacing: 5) {
                Image(systemName: Self.icons[fx.rawValue]).font(.title3).frame(height: 22)
                Text(fx.title).font(.callout).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(on ? Color.accentColor : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
            .foregroundStyle(on ? Color.white : Color.primary)
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .help(fx.help)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private func strength(_ e: EffectSettings) -> some View {
        HStack {
            Text("Strength").foregroundStyle(.secondary)
            Slider(value: Binding(get: { e.strength }, set: { v in model.setEffect { $0.strength = v } }), in: 0...1) { Text("Strength") }.labelsHidden()
            Text("\(Int((e.strength * 100).rounded())) %").monospacedDigit().frame(width: 48, alignment: .trailing)
        }
        if route.voice != nil, route.effectStrength < e.strength - 0.01 {
            Label("Held at \(Int((route.effectStrength * 100).rounded())) % so the speaker doesn't squeal. "
                  + (route.voice?.loopDB == nil ? "Set Up Again measures how much more is safe." : "Moving the mic away from the TV and setting up again allows more."),
                  systemImage: "waveform.badge.exclamationmark").font(.callout).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private func key(_ e: EffectSettings) -> some View {
        HStack(spacing: 10) {
            Text(e.effect.usesRootOnly ? "Robot's note" : "Song key").foregroundStyle(.secondary)
            Picker("Key", selection: Binding(get: { e.root }, set: { v in model.setEffect { $0.root = v; $0.findKey = false } })) {
                ForEach(0..<12, id: \.self) { Text(EffectSettings.notes[$0]).tag($0) }
            }
            .labelsHidden().fixedSize().disabled(e.scale == .any && !e.effect.usesRootOnly)
            if !e.effect.usesRootOnly {
                Picker("Scale", selection: Binding(get: { e.scale }, set: { v in model.setEffect { $0.scale = v; $0.findKey = false } })) {
                    Text("Any note").tag(EffectSettings.Scale.any)
                    Text("Major").tag(EffectSettings.Scale.major)
                    Text("Minor").tag(EffectSettings.Scale.minor)
                }
                .labelsHidden().fixedSize()
            }
            Toggle("Find it from the music", isOn: Binding(get: { e.findKey }, set: { v in model.setEffect { $0.findKey = v } }))
            Spacer()
            if let note = model.sungNote { Text("You: \(note)").monospacedDigit().foregroundStyle(.secondary) }
        }
        if e.findKey {
            switch model.songStatus {
            case .off: Text("Starts listening when the sound is running.").font(.callout).foregroundStyle(.secondary)
            case .listening: Label("Listening to the music. This takes about 10 seconds.", systemImage: "ear").font(.callout).foregroundStyle(.secondary)
            case .found(let k): Label("The song is in \(k).", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
            case .silent:
                Label("No music heard. Play the song. If it is playing, allow Live USB Audio in System Settings → Privacy & Security → Screen & System Audio Recording.", systemImage: "speaker.slash")
                    .font(.callout).foregroundStyle(.orange)
            case .failed(let why): Label("\(why). Pick the key by hand.", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
        } else if e.scale == .any && !e.effect.usesRootOnly {
            Text("Without a key, it uses the closest of all 12 notes. Setting the key sounds better.").font(.callout).foregroundStyle(.secondary)
        }
    }
}
