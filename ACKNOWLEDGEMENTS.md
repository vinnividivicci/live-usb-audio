# Acknowledgements

## Based on

**[Audio Router Lite](https://github.com/Rexcain/audio-router-lite)** 0.1.0, Copyright © 2026 Rexcain, GPL-3.0-or-later. Live USB Audio is a modified version of it. The audio engine, device handling, routing pages and app icon come from there; the README lists what changed.

## Libraries

None are bundled. The app uses only the frameworks that come with macOS.

## Published methods

These are independent implementations of published methods. No code was copied; credit is given as a courtesy.

- Pitch detection: A. de Cheveigné and H. Kawahara, "YIN, a fundamental frequency estimator for speech and music", Journal of the Acoustical Society of America 111(4), 2002.
- Pitch-synchronous overlap-add: E. Moulines and F. Charpentier, "Pitch-synchronous waveform processing techniques for text-to-speech synthesis using diphones", Speech Communication 9(5–6), 1990.
- Song key profiles (the 24 numbers in `SongKey.swift`): C. L. Krumhansl and E. J. Kessler, "Tracing the dynamic changes in perceived tonal organization in a spatial representation of musical keys", Psychological Review 89(4), 1982.
- Reverb: J.-M. Jot and A. Chaigne, "Digital delay networks for designing artificial reverberators", AES 90th Convention, 1991.

## Tools

Audio Router Lite and Live USB Audio were developed with the assistance of [Claude Code](https://claude.com/claude-code), Anthropic's AI coding tool.
