// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import AudioRouterKit
import SwiftUI

/// Finds out which device adds the delay: one change, one measurement, one answer at a time.
struct DoctorCard: View {
    @Environment(AppModel.self) private var model
    let doctor: DelayDoctor
    let step: DoctorStep

    var body: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 28) {
                VStack(spacing: 8) {
                    SoundDiscView(disc: model.disc, size: 280)
                    SoundDiscLegend(disc: model.disc)
                }
                VStack(alignment: .leading, spacing: 14) {
                    if step == .ask { question } else { progress }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(20)
        }
    }

    @ViewBuilder private var question: some View {
        Text("What's slow?").font(.title.weight(.semibold))
        Text("The app measures the delay, then you change one thing at a time and it measures again. What plays the sound right now?")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Button("The TV's own speakers") { model.beginDoctor(soundBar: false) }
        Button("A sound bar, receiver or other speakers on the TV") { model.beginDoctor(soundBar: true) }
        Button("Cancel") { model.closeDoctor() }.buttonStyle(.link)
    }

    @ViewBuilder private var progress: some View {
        if let next = doctor.next {
            let number = (doctor.tests.firstIndex(of: next) ?? 0) + 1
            Text("Test \(number) of \(doctor.tests.count)").font(.callout).foregroundStyle(.secondary)
            Text(Self.title(next)).font(.title2.weight(.semibold))
            Text(Self.instructions(next)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if case .failed(let why) = step {
                Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if step == .measuring {
                    ProgressView().controlSize(.small)
                    Text("Measuring…")
                } else {
                    Button("Measure") { model.measureDoctorTest() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    if next != .baseline { Button("Skip") { model.skipDoctorTest() } }
                }
                Button("Close") { model.closeDoctor() }
            }
        } else {
            Text("Where the delay comes from").font(.title2.weight(.semibold))
        }
        if let base = doctor.run(.baseline), let total = base.total {
            DelayBar(parts: doctor.parts, total: total, estimated: base.estimated, title: "At the start:")
            VStack(alignment: .leading, spacing: 3) {
                result("Without the sound bar", doctor.soundBar)
                result("With Game Mode", doctor.gameMode)
                result("Through the cable", doctor.cable)
                if let m = doctor.microphone { Text(String(format: "Your microphone answers about %.0f ms after the Mac's own.", m * 1000)) }
                if doctor.runs.count > 1 {
                    Text(String(format: "Now: about %.0f ms", (total - (doctor.soundBar ?? 0) - (doctor.gameMode ?? 0)) * 1000)).fontWeight(.semibold)
                }
            }
            .font(.callout)
        }
        if doctor.next == nil {
            Text("Your options").font(.headline)
            ForEach(doctor.advice) { a in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(a.title).fontWeight(.semibold)
                        if let s = a.saves { Text(String(format: "saves %.0f ms", s * 1000)).foregroundStyle(.green) }
                    }
                    Text(a.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                if let c = doctor.cable, c > 0.005 { Button("Use the Cable") { model.useCableOutput(); model.closeDoctor() } }
                Button("Done") { model.closeDoctor() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder private func result(_ what: String, _ saved: Double?) -> some View {
        if let s = saved {
            Text(abs(s) < 0.002 ? "\(what): no difference" : String(format: "%@: %.0f ms %@", what, abs(s) * 1000, s > 0 ? "faster" : "slower")).monospacedDigit()
        }
    }

    static func title(_ t: DelayTest) -> String {
        switch t {
        case .baseline: return "Measure it as it is"
        case .tvSpeakers: return "Take the sound bar out"
        case .gameMode: return "Turn on Game Mode"
        case .micCompare: return "Check the microphone"
        case .cable: return "Try a cable instead of the TV"
        }
    }

    static func instructions(_ t: DelayTest) -> String {
        switch t {
        case .baseline: return "Change nothing. Pause the music, leave the Mac where it is, and hold your mic toward the speaker."
        case .tvSpeakers: return "On the TV, set the sound output to the TV's own speakers and turn the sound bar off. If the Mac is plugged into the bar, plug it into the TV. Check that you hear the Mac through the TV."
        case .gameMode: return "Turn on Game Mode on the TV for the Mac's HDMI input. It is usually in the picture, connection or external device settings. Leave everything else as it is."
        case .micCompare: return "Hold your mic right next to the Mac's keyboard, pointing at the speaker. Both microphones then hear the sound at the same moment, and any difference is your mic's own delay."
        case .cable: return "Connect the interface's output to the sound bar's AUX input or to powered speakers, with the volume low at first. Skip this if you have no cable."
        }
    }
}
