# RTABar

A macOS menu bar app that shows a real-time analyzer (RTA) and a stereo level
meter for the audio on your Mac. Click the menu bar icon for a dropdown, or pop
it out into its own window.

- **Sources:** system audio (Core Audio tap), any output device (tap), or any
  input device (BlackHole, microphones, audio interfaces), with channel-pair
  selection for multi-channel devices.
- **Level meter:** absolute dBFS peak, RMS and peak hold, with headroom shown
  above 0 dBFS. Output sources can be measured pre- or post-volume control.
- **RTA:** 8192-point FFT, raw bins or 1/24 to 1-octave bands, smoothing,
  peak hold, slope compensation, adjustable range and dB offset, bars / line /
  filled styles, custom colors.
- **Doesn't alter your audio.** It only listens.

## Requirements

- macOS 15 (Sequoia) or later. Intel and Apple silicon.
- Xcode 16.x

## Build and run

1. Open `RTABar.xcodeproj` in Xcode.
2. Select the RTABar target, then Signing & Capabilities, and choose your
   team (a free personal team works). Use a bundle identifier of your own.
3. Hardened Runtime needs **Audio Input** ticked (Resource Access) so macOS
   can ask for microphone access.
4. `Info.plist` (next to the `.xcodeproj`) holds the permission descriptions.
   The target's `INFOPLIST_FILE` build setting points at it.
5. Press Run (⌘R). The app has no Dock icon; look for the waveform icon in the
   menu bar.

### Install a release build

Product → Archive → Distribute App → Copy App, then move `RTABar.app` to
`/Applications`. Sign it with a real team; otherwise macOS may forget the
audio permissions after each rebuild and Launch at Login may not work.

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
