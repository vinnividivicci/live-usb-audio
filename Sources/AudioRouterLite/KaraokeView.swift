// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import AudioRouterKit
import SwiftUI

/// One screen for the main use: mic → TV, on top of whatever the Mac is playing there.
/// Edits the first route; the Routing page shows the same route with every option.
struct KaraokeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Karaoke").font(.largeTitle.weight(.semibold))
                    Text("Sends your microphone to the TV as fast as possible. The Mac plays the music there itself, and the two mix at the output.")
                        .foregroundStyle(.secondary)
                }
                if model.setup != .none {
                    SetupCard(step: model.setup)
                } else if let doctor = model.doctor {
                    DoctorCard(doctor: doctor, step: model.doctorStep)
                } else if let route = model.routes.first {
                    devices(route)
                    voice(route)
                    EffectsCard(route: route)
                    delay(route)
                } else {
                    Button("Set Up Microphone") { model.addKaraokeRoute() }
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(20)
        }
    }

    // MARK: Devices

    private func devices(_ route: Route) -> some View {
        let mic = model.device(for: route.input, input: true)
        let tv = model.device(for: route.output, input: false)
        return GroupBox("Devices") {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("Microphone").foregroundStyle(.secondary)
                    Picker("Microphone", selection: Binding(get: { mic?.uid ?? "" }, set: { model.setKaraokeMic(uid: $0) })) {
                        if mic == nil { Text(route.input.map { "\($0.name) (not connected)" } ?? "Plug in your USB interface…").tag("") }
                        ForEach(model.inputDevices) { Text($0.name).tag($0.uid) }
                    }
                    .labelsHidden()
                }
                if let mic, mic.inputChannels > 1 {
                    GridRow {
                        Text("Mic plugged into").foregroundStyle(.secondary)
                        Picker("Mic plugged into", selection: Binding(get: { route.inputChannelsUsed.first ?? 0 }, set: { model.setKaraokeChannel($0) })) {
                            ForEach(0..<min(mic.inputChannels, 32), id: \.self) { Text("Input \($0 + 1)").tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                GridRow {
                    Text("TV").foregroundStyle(.secondary)
                    Picker("TV", selection: Binding(get: { tv?.uid ?? "" }, set: { model.setKaraokeTV(uid: $0) })) {
                        if tv == nil { Text(route.output.map { "\($0.name) (not connected)" } ?? "Connect the TV by HDMI…").tag("") }
                        ForEach(model.outputDevices) { Text($0.name).tag($0.uid) }
                    }
                    .labelsHidden()
                }
                if let tv {
                    GridRow {
                        Text("Mac sound").foregroundStyle(.secondary)
                        if model.defaultOutputUID == tv.uid {
                            Label("Plays on \(tv.name)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            HStack {
                                Label("Plays somewhere else", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                Button("Play Mac Sound on \(tv.name)") { model.playMacSoundOnTV() }
                            }
                        }
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Voice

    private func voice(_ route: Route) -> some View {
        GroupBox("Voice") {
            HStack(spacing: 20) {
            if route.voice != nil, model.runtime[route.id] != nil {
                VStack(spacing: 6) {
                    SoundDiscView(disc: model.disc, size: 220)
                    SoundDiscLegend(disc: model.disc)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { route.gainDB }, set: { model.setKaraokeGain($0) }), in: -30...Route.maxGainDB) { Text("Volume") }
                        .labelsHidden()
                    Text(String(format: "%+.0f dB", route.gainDB)).monospacedDigit().frame(width: 52, alignment: .trailing)
                    Toggle("Mute", isOn: Binding(get: { route.muted }, set: { model.setKaraokeMuted($0) })).toggleStyle(.button)
                }
                if let rt = model.runtime[route.id], let ch = route.inputChannelsUsed.first {
                    LiveChannelMeter(label: "Mic", input: true, device: rt.inputDeviceID, channel: ch)
                }
                if model.voiceBackoff > 0 {
                    HStack {
                        Label(String(format: "Turned down %.0f dB to stop squealing. Move the mic away from the speaker.", model.voiceBackoff), systemImage: "waveform.badge.exclamationmark")
                            .foregroundStyle(.orange)
                        Button("Restore") { model.restoreVoice() }
                    }
                }
                HStack {
                    Button(route.voice == nil ? "Set Up Automatically…" : "Set Up Again…") { model.showSetup() }
                    Text(route.voice.map { String(format: "Boosted %.0f dB, evened out and limited so loud notes don't distort.", $0.boostDB) }
                         ?? "Boosts the voice to match the music.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.routeStatus[route.id]?.warnings ?? [], id: \.self) {
                    Label($0, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
            }
            }
            .padding(6)
        }
    }

    // MARK: Delay

    private func delay(_ route: Route) -> some View {
        GroupBox("Delay") {
            VStack(alignment: .leading, spacing: 10) {
                if let mac = model.macDelay(for: route.id) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(String(format: "%.1f ms", mac * 1000)).font(.title.weight(.semibold).monospacedDigit())
                        Text("in the Mac (calculated from the buffers and what the drivers report)").foregroundStyle(.secondary)
                    }
                    if let s = model.routeStatus[route.id]?.stats {
                        let skipped = (model.routeStatus[route.id]?.health).map { $0.inputGlitches + $0.outputGlitches } ?? 0
                        Text("Dropouts since start: \(s.underruns + s.overruns + skipped)")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Press Start to see the Mac's delay.").foregroundStyle(.secondary)
                }
                Divider()
                if let run = model.lastDelay, let total = run.total {
                    DelayBar(parts: DelayBar.parts(run), total: total, estimated: run.estimated)
                }
                HStack {
                    Button("Find Out What's Slow…") { model.openDoctor() }.disabled(!model.karaokeReady)
                    Text("Measures the real delay with test sounds and tells the TV, sound bar and microphone apart.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
