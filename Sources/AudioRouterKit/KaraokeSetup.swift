// Part of Live USB Audio, GPL-3.0-or-later. Added 2026-12-30.
import Foundation

/// Picks the devices for "mic on a USB interface → TV", so the common case needs no configuration.
public enum KaraokeSetup {
    /// USB inputs only: the built-in mic next to speakers would feed back. M-Audio devices win.
    public static func pickMic(_ devices: [AudioDeviceInfo]) -> AudioDeviceInfo? {
        let usb = devices.filter { $0.hasInput && $0.transport == .usb && $0.isAlive }
        return usb.first { isMAudio($0) } ?? usb.first
    }

    /// The TV: HDMI or DisplayPort (USB-C adapters). When there are several, the one macOS already plays to.
    public static func pickTV(_ devices: [AudioDeviceInfo], defaultOutputUID: String?) -> AudioDeviceInfo? {
        let tvs = devices.filter { $0.hasOutput && ($0.transport == .hdmi || $0.transport == .displayPort) && $0.isAlive }
        return tvs.first { $0.uid == defaultOutputUID } ?? tvs.first { $0.transport == .hdmi } ?? tvs.first
    }

    /// One microphone channel to both front speakers. (A 2-input interface mapped 1→1, 2→2 would
    /// put the voice on the left speaker only.)
    public static func micCrosspoints(channel: Int, outputChannels: Int) -> [Crosspoint] {
        (0..<min(2, max(outputChannels, 0))).map { Crosspoint(input: channel, output: $0) }
    }

    static func isMAudio(_ d: AudioDeviceInfo) -> Bool {
        let s = (d.name + " " + d.manufacturer).lowercased()
        return s.contains("m-track") || s.contains("m-audio")
    }
}
