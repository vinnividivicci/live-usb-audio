# Live USB Audio

Sing into a USB audio interface and hear yourself on the TV with as little delay as the Mac allows, over whatever the Mac is playing (YouTube karaoke, for example).

A native macOS app: real-time engine in C, interface in Swift. macOS 15 or later. It is a modified version of [Audio Router Lite](https://github.com/Rexcain/audio-router-lite) by Rexcain.

## Use it

Download the app from Releases (Apple silicon), or build it:

```bash
ARCHS=arm64 ./scripts/build-app.sh
open "build/Live USB Audio.app"
```

1. Plug in the interface and connect the TV by HDMI. The app picks both (USB microphone, HDMI/DisplayPort output).
2. Click **Start Setup**, allow the microphone and pause the music. The app plays short test sounds on every output while every microphone listens, then asks for a moment of silence and a few seconds of singing. From then on it starts by itself when you open it.
3. Play a song. The Voice slider makes small changes; **Set Up Again** relearns everything, for example after moving the mic or changing its gain knob.
4. **Find Out What's Slow** measures the real delay and steps you through changing one thing at a time (sound bar, Game Mode, microphone, cable), then lists your options with what each one saved.

### Voice effects

One tap on the Karaoke page, each with a strength slider:

- **Studio** (default), **Ballad**, **Echo**, **Double**, **Radio**: no delay added to your direct voice.
- **Gentle Tuning**, **Pop Star**, **Harmony**: these work on pitch. Tuning has to hear a little of each note first: 1 to 6 ms in the tests, longest for low voices. Harmony keeps your own voice immediate; only the added voices come later. Pick the song's key, or let the app find it from the music (macOS asks for permission to listen to the Mac's sound; it is analyzed in memory and never stored).
- **Chipmunk** and **Robot**, for fun: about 9 and 3 ms.

Effects also make the speaker louder for the mic, so the app holds their strength where the setup's measurements say it could squeal.

### The sound disc

Everything on the disc is measured sound, never decoration. The angle is pitch and the distance from the center is time. A test sweep draws a blue curve, and what the microphone heard draws the same curve in orange, further out: the gap is the delay, and fainter curves behind it are echoes in the room. When you sing, each ring is a moment of your voice. The rim shows how loud the mic is (blue) and how loud your voice goes out (orange), against the level of loud music (white mark).

### What the setup works out

- which input the mic is on, and whether it hears the TV
- the real delay of the TV and of every other output, and whether one of them is faster
- how strongly the TV feeds back into the mic, which limits the boost before it squeals
- how loud you sing, which sets the boost
- whether the smallest buffers hold up on this Mac; if not, it switches to larger ones

## How it stays fast

- Only the microphone goes through the app. The music goes straight to the same output and macOS mixes them.
- **Fastest** mode asks for 16-frame device buffers and starts with a 0.5 ms safety margin. Each dropout adds 0.5 ms, up to 6 ms, so the delay settles at what your Mac and devices can sustain. The margin resets when you press Start.
- The interface and the TV run on separate clocks. A resampler with a 16-frame delay corrects the drift continuously.

Router buffering at 48 kHz, in simulation with two independent clocks: 1.50 ms in Fastest, 4.83 ms in Low Latency. Device, HDMI and TV delays come on top.

Measured on an M5 MacBook Pro with an M-Audio M-Track Solo and a Samsung TV with a sound bar over HDMI: about 137 ms from mic to speaker, of which about 19 ms is the Mac (12 ms is a fixed reserve in the HDMI driver) and the rest is the TV, sound bar and air. No dropouts in 45 s with six of ten cores loaded.

## Voice level

Karaoke mics on USB interfaces often arrive 30 to 50 dB below the music. The setup measures your singing and boosts it to about the level of loud music. After the boost, a compressor evens out the voice and a limiter keeps it from ever clipping. Background noise is turned down 12 dB between phrases, and rumble below 90 Hz is removed. If the speaker feeds back into the mic, the app hears the squeal and turns the boost down in 3 dB steps. None of this adds buffering.

## Command line

```bash
swift run -c release ardiag list        # devices
swift run -c release ardiag live        # mic → TV without the window, prints delay and dropouts
swift run -c release ardiag roundtrip   # chirp test
swift run -c release ardiag check --out TV --in MIC,MIC   # the setup's sound check on one output
swift run -c release ardiag voice       # full voice path, heard by the Mac's own mic (coded bursts)
swift run -c release ardiag songkey     # key of the music playing on the Mac
swift run -c release RouterTests        # automated tests
```

## Changes from Audio Router Lite (2026-12-30, 2026-12-31)

Karaoke page and automatic device choice; voice boost, compressor, limiter, noise reduction and squeal control; ten voice effects and song key detection; automatic setup with a sound check on all inputs and outputs; sound disc; guided delay finder; mono mic to both speakers; Fastest mode with adaptive margin and faster clock lock; drift learning restarts after an early dropout; skipped-cycle detection; round-trip measurement; input rate follows the output; input buffer no longer counted twice in the displayed latency.

## License

Original work Copyright © 2026 Rexcain. Modifications Copyright © 2026 the Live USB Audio contributors.

Live USB Audio is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License version 3 (or, at your option, any later version), as published by the Free Software Foundation. It is distributed WITHOUT ANY WARRANTY. See [LICENSE](LICENSE) for the full text. Anyone who gets the app must also be able to get its source.

## Acknowledgements

Based on [Audio Router Lite](https://github.com/Rexcain/audio-router-lite) by Rexcain. No third-party libraries are included. See [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md) for the published methods behind the pitch, key and reverb code. Developed with the assistance of [Claude Code](https://claude.com/claude-code), Anthropic's AI coding tool.
