# Changelog

## 1.3.2

- **Updates work from now on.** Releases are signed with one permanent key,
  so Obtainium and Android update over the installed app. Coming from 1.3.1
  or older, uninstall once first: those were each signed with a different
  key.
- **WWV time code is only trusted when confirmed.** The time code has no
  parity, so one misread bit could name another minute, hour or year. A
  frame is now used only when it agrees with the minute tone or with a
  second frame; otherwise the result keeps whole-second confidence and says
  the time code was unconfirmed. When the clock is far out, listening goes
  on up to 195 s for a second frame. Idea from JS8-Tactical's port of this
  decoder (s2underground/JS8-Tactical#146).
- The result explains more: unsteady ticks, no grid square set, a time code
  frame that was misread, and a big change from the last WWV result.
- The sync stops with a clear message if audio stops arriving for 10 s.
- Example grid squares in the app are now EM12 / FM18.

## 1.3.1

- Renamed **GPS UTC Clock + WWV Decoder**.
- **Fixed: Hamlib CAT didn't load in release builds** (1.3.0 from GitHub).
  The release build's code shrinker removed the Java methods Hamlib's native
  code calls; they are now kept.
- Practice mode simulates the travel time from WWV for your grid square, so
  a practice run comes out as exact as a real one.
- README: WWV screenshots, and how to reuse the MIT-licensed WWV decoder in
  your own app.

## 1.3.0

- **WWV time sync**: check the phone clock against WWV/WWVH on a shortwave
  radio when GPS can't see the sky. Ticks, minute tone and the BCD time code
  are decoded on the phone. The result shows how far off the system clock is,
  and the app's clocks and floating chip use it.
- Tuning by hand (any receiver) or by **Hamlib CAT** over USB (any of 229 HF
  radios). Receive only: no transmit command, RTS/DTR always held low; the
  radio's frequency and mode are put back afterwards.
- Only WWV frequencies the selected radio can receive are offered, and every
  tune is read back. The QRP Labs QMX is left out of the list: it only tunes
  the ham bands, so it can't hear WWV.
- Tested on real WWV: Tecsun PL-368 over its speaker into the phone mic, and
  FT-857D over Hamlib with a DigiRig, agree to within a millisecond.
- Clicks are told apart from ticks (a DigiRig's sound card picks up faint
  clicks from serial traffic), and near-silent audio is flagged instead of
  listened to for two minutes.
- **Practice** mode with simulated WWV, no radio needed.
- **Grid square from GPS** in one tap, with an in-app "Why?" explaining that
  it corrects for WWV's travel time to you.
- The main screen, sync panel and floating chip now say where the time came
  from (GPS or WWV) and whether the system clock is fast or slow.
- Debug builds install as a separate app (`.dev`) beside the release.

## 1.2.0

- **Landscape** genuinely works now — UTC and LOCAL side by side, sync panel and
  the Force GPS Fix button in a row, nothing clipped. (1.1.0's attempt still
  overflowed.) Short viewports scroll.
- **Fixed the geolocator-only fallback offset.** It used to fold a measured
  "fix age" back into the correction, which cancelled out exactly the
  system-clock error it was meant to show. It now just trusts the fresh fix
  timestamp. The `gps_time_plugin` path (the normal case) was already correct.
- The offset calculations are extracted as pure functions with unit tests
  (`test/gps_offset_test.dart`, `test/settings_service_test.dart`).

## 1.1.0

- **Floating UTC chip (Android)** — an always-on-top pill showing GPS-corrected
  UTC over any other app (e.g. JS8Call). Amber = system clock, green =
  GPS-synced; tap to expand, drag to move. Enable/disable in Settings; first use
  sends you to Android's "Appear on top" permission screen.
- **Appearance: System / Light / Dark** toggle in Settings, persisted. Defaults
  to Dark.
- First pass at a landscape layout (still had overflow issues — see 1.2.0).
- App display name is now "GPS UTC Clock".

## 1.0.2

- Real launcher icon (clock + reticle + satellite + GPS pin) on Android and iOS.
- `releases/latest/download/gps-utc-clock.apk` permalink always points at the
  newest build.

## 1.0.0

- Initial release: live UTC (always 24-hour) and local time, in-app 12/24-hour
  toggle, Force GPS Fix with fix-age-adjusted trusted time via `gps_time_plugin`,
  live "last GPS sync" label.
