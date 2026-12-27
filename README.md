# WaveDeck for iPhone

The iPhone and iPad version of WaveDeck, in Swift and SwiftUI (iOS 16 and newer). This folder is
complete on its own: copy it anywhere and build it.

## Build and install with xtool (Ubuntu, Windows with WSL, or Mac)

With xtool set up (`xtool setup`) and the iPhone connected and unlocked:

```bash
cd WaveDeck-iOS   # this folder
xtool dev         # builds, signs and installs WaveDeck on the iPhone
```

`xtool dev build` only builds, into `xtool/WaveDeck.app`.

The first time, the iPhone may ask you to turn on Developer Mode (Settings > Privacy & Security) and
to trust your Apple ID (Settings > General > VPN & Device Management). With a free Apple ID, Apple
makes the app expire after 7 days; run `xtool dev` again to renew it.

## What is where

| Path | What it is |
| --- | --- |
| `WaveDeck/Audio` | Equalizer, 8D, radio streaming, player |
| `WaveDeck/Data` | Presets, settings, radio directory, account |
| `WaveDeck/UI` | Screens and colours |
| `Resources` | Songs, videos, pictures, fonts, icon. New files must also be listed in `xtool.yml` |
| `Info.plist` | App permissions and the account server's public address and key |
| `Package.swift`, `xtool.yml` | The xtool project |
| `project.yml`, `Xcode`, `WaveDeckTests`, `WaveDeckUITests` | Only for Xcode on a Mac (`xcodegen`) and the tests on GitHub |

## Wi-Fi transfer

Audio or Video > Add over Wi-Fi shows an address and a code. Open the address on a computer on the same Wi-Fi,
enter the code and drop songs or videos in. It runs only while that screen is open.

## Differences from Android

- The equalizer and 8D audio work on radio, songs added from Files and built-in songs. They don't reach
  videos or radio stations that only offer HLS or Ogg streams.
- Cloud apps have their own equalizer inside the page (`WebEqualizer.swift`). It works only where the site and iOS
  pass the sound on, never on protected music, and for a site that gives it silence it
  first asks for a plain file instead of a stream (often 360p), then turns itself off.
- An iPhone app can't read the Music library's protected songs, so songs are added from Files.
- Car mode, the personal broadcast, the floating player and Arabic text are not in this version yet.
- The presets backup uses the same account as Android.

## License

The code is under the [MIT License](LICENSE). It doesn't cover the songs, videos, pictures and icon in `Resources` and
`Xcode`, or the fonts (JetBrains Mono, Plus Jakarta Sans, Space Grotesk), which keep their own licenses.
