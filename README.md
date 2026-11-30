# RTABar

A macOS menu bar app that shows a real-time analyzer (RTA) and a stereo level
meter for the audio on your Mac. Click the menu bar icon for a dropdown, or pop
it out into its own window.

Inspired by, and works nicely with, FineTune (https://github.com/ronitsingh10/FineTune).

This app is almost entirely vibe coded, and I made it because I wanted it. If you want to use it, here you go!

- **Sources:** system audio (Core Audio tap), any output device (tap), or any
  input device, with channel-pair
  selection for multi-channel devices.
- **Level meter:** absolute dBFS peak, RMS and peak hold, with headroom shown
  above 0 dBFS. Output sources can be measured pre- or post-volume control.
- **RTA:** 8192-point FFT, raw bins or 1/24 to 1-octave bands, smoothing,
  peak hold, slope compensation, adjustable range and dB offset, bars / line /
  filled styles, custom colors.
- Only meters audio, doesn't modify it.

## Requirements

- macOS 15 (Sequoia) or later. Intel and Apple silicon.

## Install

- This app is unsigned, because I don't want to pay money. I'm not trying to get you to install malware.
- With that in mind, your computer will be mad at you when you try to open the app. Go to system settings →     privacy and security, scroll to the bottom, and click "open anyway."
  
## Permissions

- **System / output audio:** macOS asks for system audio recording access
  (System Settings → Privacy & Security → Screen & System Audio Recording).
- **Input devices:** macOS asks for microphone access.

## Notes on the numbers

Levels are dBFS. A full-scale sine reads 0 dB in the RTA (sine peak), and the
meter shows the true sample peak and RMS. Float audio can exceed 0 dBFS before
the output stage; the meter shows that rather than hiding it.

## License

MIT
