# GPS UTC Clock + WWV Decoder

<div align="center">

<a href="https://apps.obtainium.imranr.dev/redirect?r=obtainium://add/https://github.com/doodlecomms/gps_utc_clock">
  <img src="https://raw.githubusercontent.com/ImranR98/Obtainium/main/assets/graphics/badge_obtainium.png" alt="Add to Obtainium" height="56">
</a>

Don't have Obtainium yet? [Install it first](https://obtainium.imranr.dev), then come back and tap the badge.

**[Obtainium](https://obtainium.imranr.dev) is the best and preferred way to install this app** — it downloads the app straight from this repo's releases and checks for updates for you, so you're told when a new version is out and can update with one tap. With Obtainium installed, you tap the badge on your phone, then **Add**, then **Install**. See [Install](#install) for details.

</div>

## What is this?

When you're off-grid — no cell signal, no Wi-Fi, so no NTP time sync — your
phone's clock can drift, and that matters for **JS8Call**, which needs an
accurate clock to decode and transmit (so do FT8, FT4 and the other digital
modes). **GPS UTC Clock + WWV Decoder** is an Android app that shows live UTC
and local time side by side and checks the phone clock two ways, with no
network at all:

- **GPS**: one tap takes the time from a fresh satellite fix.
- **WWV decoder**: listens to NIST's shortwave time stations WWV/WWVH through
  any radio (phone mic by the speaker, a USB sound card, or a DigiRig), decodes
  the second ticks, the minute tone and the 100 Hz BCD time code, and tells you
  how far off the clock is, typically to within a few milliseconds. With a CAT
  cable it can tune the radio itself through Hamlib (229 HF radios),
  **receive only**.

The WWV decoder is plain Dart with no dependencies, MIT-licensed, and made to
be lifted into other apps: see [Reuse the WWV decoder](#reuse-the-wwv-decoder).

A floating always-on-top chip can also show the GPS-corrected UTC time over
JS8Call itself, so you can check or nudge its clock without switching apps
(see [Floating UTC chip](#floating-utc-chip-android) below).

Android first; the code is structured so an iOS build is a small change
(see [iOS later](#ios-later) below).

---

## Install

### With Obtainium (best, preferred)

<a href="https://apps.obtainium.imranr.dev/redirect?r=obtainium://add/https://github.com/doodlecomms/gps_utc_clock">
  <img src="https://raw.githubusercontent.com/ImranR98/Obtainium/main/assets/graphics/badge_obtainium.png" alt="Add to Obtainium" height="48">
</a>

Don't have Obtainium yet? [Install it first](https://obtainium.imranr.dev), then come back and tap the badge.

[Obtainium](https://obtainium.imranr.dev) is a free, open-source Android app that
installs apps straight from their GitHub releases and keeps checking for updates,
so you always know when a new build of this app is out.

1. Install Obtainium (link above) if you haven't already.
2. On your phone, tap the badge above — Obtainium opens with this app already
   filled in. Tap **Add**.
   (If the badge doesn't open Obtainium, open Obtainium, tap **Add App**, and
   paste in `https://github.com/doodlecomms/gps_utc_clock`.)
3. Tap **Install**, and allow installing unknown apps when Android asks.

### Direct download

#### **[Download gps-utc-clock.apk](https://github.com/doodlecomms/gps_utc_clock/releases/latest/download/gps-utc-clock.apk)**

[![Latest release](https://img.shields.io/github/v/release/doodlecomms/gps_utc_clock?label=latest%20release&sort=semver)](https://github.com/doodlecomms/gps_utc_clock/releases/latest)
[![Download APK](https://img.shields.io/badge/download-gps--utc--clock.apk-2ea44f)](https://github.com/doodlecomms/gps_utc_clock/releases/latest/download/gps-utc-clock.apk)

That link always serves the newest release. Or browse every version on the
**[Releases page](https://github.com/doodlecomms/gps_utc_clock/releases)** (also
linked in the right-hand sidebar of the repo home page).

**Installing:** open the `.apk` on your Android phone and allow "install unknown
apps" for whatever opened it (browser / Files). Android warns about the source
— expected for an app from outside the Play Store.

**Updating from 1.3.1 or older:** uninstall the old app once, then install
the new one. Releases before 1.3.2 were each signed with a different key, so
Android won't update over them. From 1.3.2 on every release uses the same
key, and Obtainium updates normally.

### On a laptop? Scan this QR code

<p align="center"><img src="docs/qr/latest-release.png" alt="QR code linking to the latest release APK" width="200"></p>

Scan it with your phone's camera to jump straight to the newest
`gps-utc-clock.apk` — handy when you're reading this on a laptop and want the
app on your phone without typing a URL or emailing yourself a link.

---

## Screenshots

**WWV decoder** (shown in Practice mode, with simulated WWV)

| Listening: ticks found | Result: time code read | Setup |
| --- | --- | --- |
| ![WWV sync listening](docs/screenshots/wwv-live.png) | ![WWV sync result](docs/screenshots/wwv-result.png) | ![WWV sync setup](docs/screenshots/wwv-setup.png) |

| Hamlib CAT tuning (receive only) | 229 HF radios |
| --- | --- |
| ![Hamlib CAT settings](docs/screenshots/wwv-hamlib.png) | ![Radio model picker](docs/screenshots/wwv-radios.png) |

**Clock, settings and floating chip**

| Main | Settings | Floating chip over JS8Call |
| --- | --- | --- |
| ![Main screen](docs/screenshots/main.png) | ![Settings](docs/screenshots/settings.png) | ![Floating chip over JS8Call](docs/screenshots/overlay.png) |

![Landscape](docs/screenshots/landscape.png)

---

## Build from source

```bash
flutter pub get
flutter run          # with an Android device connected
```

Tested on Android 16 (Samsung SM-A156U1). Minimum Android API 24 (required by
`gps_time_plugin`).

## What it does

| Element | Behaviour |
| --- | --- |
| **UTC** | Large digits, **always** `HH:mm:ss` 24-hour. Hard-coded formatter — never inherits the device 12/24-hour setting. |
| **Local** | Digits below UTC. 12-hour `hh:mm:ss AM/PM` or 24-hour `HH:mm:ss`, chosen by the in-app toggle only (not the system setting). Defaults to **12-hour**, persisted via `shared_preferences`. |
| Both clocks | Tick once per second. Driven by the system clock until a GPS sync applies an offset. |
| **Force GPS Fix** | Requests a fresh, high-accuracy fix: `LocationAccuracy.best` + `forceLocationManager: true` (legacy Android LocationManager = real GPS provider, not fused/network, not last-known). 60 s timeout. |
| **Last GPS sync** | Live "x min ago" / "Never", plus offset, fix age, accuracy and which mechanism produced the offset. |
| Progress / errors | Spinner + "Searching for satellites…" while fixing; clear error state on timeout/denied/services-off with retry. |
| Layout | Portrait: UTC emphasised above LOCAL. Landscape: the two clocks side by side. Scrolls if the viewport is too short (split-screen). |
| Settings (gear → bottom sheet) | Local 12/24-hour toggle; appearance System/Light/Dark (defaults to Dark); floating UTC chip (Android); "Reset to system clock" when a sync is active. All persisted via `shared_preferences`. |

## Floating UTC chip (Android)

Settings → **Floating UTC chip** shows a small always-on-top pill with the
GPS-corrected UTC time over any other app — handy for checking or nudging
**JS8Call**'s clock (its Monitor screen has a manual *Time Drift* field, and
Settings → Timing → *Auto time sync*) without switching apps.

- Amber dot = system clock, green dot = GPS-synced. Tap the chip to expand
  (date + "synced N min ago"); tap again to collapse. Drag it anywhere.
- **First time you enable it**, Android opens its *"Appear on top" / "Display
  over other apps"* screen — flip the switch on for GPS UTC Clock + WWV Decoder and go back.
  After that the in-app toggle just works.
- Turn it off from the same Settings switch. (An overlay window can't close
  itself, so there is no close button on the chip.)

## WWV time sync (shortwave radio)

No GPS sky view? **WWV Sync** checks the phone clock against NIST's time
stations **WWV** (Fort Collins) and **WWVH** (Kauai) on 2.5, 5, 10, 15, 20
and 25 MHz. Android won't let an app set the system clock, so, as with GPS,
the app **shows how far off the system clock is** and corrects its own clocks
and the floating chip. The main screen always says which source is in use
("Time from GPS" or "Time from WWV 10 MHz") and whether the system clock is
fast or slow, and by how much. Whichever source synced most recently wins.
GPS keeps working exactly as before.

**Tuning: two ways**

- **Manual**: tune the radio yourself (AM, or USB on the carrier) and press
  Start. Works with any receiver, e.g. a Tecsun PL-368 through a USB-C audio
  adapter, or just the phone's mic next to the speaker.
- **Hamlib CAT**: the app tunes the radio over its USB CAT cable with
  [Hamlib](https://github.com/doodlecomms/hamlib-android), tries the bands
  best-first for the time of day (Auto), then puts the radio's frequency and
  mode back. Hamlib's HF CAT radios that can receive WWV can be picked (radios
  that only tune the ham bands, like the QRP Labs QMX, are left out). It is **receive
  only**: the app has no transmit command (it never calls Hamlib's
  `rig_set_ptt`), holds RTS and DTR low and ignores any request to raise
  them, sends no audio to the radio, and stops a sync at once if the radio
  reports transmit.

**What it listens for** (NIST SP 250-67): the 5 ms second ticks (1000 Hz WWV,
1200 Hz WWVH), the 800 ms minute tone, and the 100 Hz BCD time code (minute,
hour, day, year). Ticks are averaged over many seconds to find the fraction
of a second; the minute tone fixes the whole seconds; the time code confirms
the minute and the date. An error over 2 s is only applied when the time code
was read (otherwise "Use anyway"). A fixed radio and audio delay can be
calibrated against a GPS sync.

**Why it asks for your grid square:** WWV's signal takes time to reach you,
about 1 ms per 300 km plus the climb to the ionosphere and back (roughly
8–10 ms on the East Coast). Without your location the app would read every
tick that much late and report the phone clock as fast by the same amount.
Your Maidenhead grid square tells it the distance so it can take that time
off. A 4-character square (like EM12) is plenty; the **target button** next to the
field fills in all 6 characters from GPS in one tap (a rough fix is enough,
so it works indoors too). The location is only turned into the grid square,
stays on the phone, and is never sent anywhere. **Practice** mode plays simulated WWV with a
random clock error, so the whole flow can be tried without a radio. It never
changes the clock.

The decoder is an independent implementation written from the NIST
documentation. [WWVSync](https://github.com/HamRadioMadeSimple/WWVSync) and
[et-wwv](https://github.com/thetechprepper/et-wwv) were the inspiration, and
et-wwv's off-air sample recording is used as a test:

```bash
WWV_REAL_WAV=/path/to/wwv-capture.wav flutter test test/wwv_real_recording_test.dart
```

## Reuse the WWV decoder

Want WWV time sync inside your own digital-mode app? Take it. Everything here
is **MIT-licensed**: use it, change it, ship it in free or paid apps, no
permission needed. Keeping the copyright notice is the only condition.

The decoder lives in [`lib/wwv/`](lib/wwv/) and is plain Dart with no
dependencies or platform code (`wwv_signal.dart` + `wwv_decoder.dart` are
all you need; `wwv_sim.dart` makes test signals). Feed it audio with the
phone's wall-clock time of each buffer, then ask for the result:

```dart
import 'package:gps_utc_clock/wwv/wwv_decoder.dart';

final dec = WwvDecoder(sampleRate: 48000);

// For every audio buffer from the radio (samples about ±1.0), pass the
// wall-clock time of its first sample in microseconds since the epoch.
dec.add(samples, firstSampleWallUs);

// Every few seconds, or when you're done listening (30-60 s is typical):
final r = dec.analyse(grid: 'EM12'); // your grid square, for travel time
if (r.ok) {
  // r.clockErrorS: phone clock minus UTC, in seconds (+ = phone fast)
  // r.check: fraction / seconds (minute tone) / date (time code read)
  print(r.summary());
}
```

The most accurate input timestamps come from the audio hardware: see
`AudioCapture.kt` for an Android `AudioRecord` + `AudioTimestamp` capture you
can copy too. Porting the decoder to Kotlin, Java, C or Python is
straightforward; it is about 900 lines.

**Third-party parts** keep their own licenses: Hamlib (`libhamlib.so`, from
[hamlib-android](https://github.com/doodlecomms/hamlib-android)) is LGPL-2.1,
loaded as a separate shared library; usb-serial-for-android is MIT. The WWV
decoder itself uses neither.

## Trusted-time math

`geolocator` alone exposes only the raw fix timestamp, not the monotonic clock, so
it can't tell a fresh fix from a stale one. This app uses
[`gps_time_plugin`](https://pub.dev/packages/gps_time_plugin) as the primary source:
on Android it combines the fix's UTC timestamp with `SystemClock.elapsedRealtimeNanos()`
to produce a **fix-age-adjusted** trusted time.

- Preferred: `offset = plugin.trustedTime − plugin.deviceTime` (same emission).
- Fallback (plugin unavailable): `offset = fixTimestamp − deviceTimeWhenReceived`.
  A forced high-accuracy `getCurrentPosition` drives the GNSS hardware and returns
  a *current* fix, so we treat it as fresh. Without the monotonic clock there's no
  way to separate a stale fix from a wrong system clock, so the fallback doesn't
  try — it just trusts the fix timestamp.

`trustedUtcNow() = DateTime.now().toUtc() + offset`. The offset and last-sync time
are in-memory only; a restart falls back to the system clock until the next fix.
Both offset paths are pure functions (`gpsOffsetFromTrustedTime`,
`gpsOffsetFromRawFix`) covered by `test/gps_offset_test.dart`.

## Files

- `lib/main.dart` — app root, wires up services, overlay entry point.
- `lib/clock_screen.dart` — the single screen + settings bottom sheet.
- `lib/gps_time_controller.dart` — GPS sync workflow, offset calculation, state.
- `lib/settings_service.dart` — persisted 12/24-hour, theme-mode, overlay prefs.
- `lib/time_format.dart` — hand-rolled (locale-free) formatters.
- `lib/utc_overlay.dart` — the floating chip widget (runs in its own engine).
- `lib/utc_overlay_controller.dart` — overlay permission / show-hide / offset feed.
- `lib/clock_correction.dart` — the active correction: newest of GPS and WWV.
- `lib/wwv/` — WWV signal constants, decoder, simulator, sync controller, screen.
- `lib/audio/audio_input.dart` — audio inputs (USB audio / mic) and Practice source.
- `lib/rig/rig_control.dart` — Hamlib rig control (Dart side).
- `android/.../AudioCapture.kt` — 16-bit capture with hardware timestamps.
- `android/.../RigChannel.kt`, `RigUsbSerial.kt`, `cpp/rig-hamlib.c` — Hamlib over USB serial.
- `android/app/src/main/jniLibs/*/libhamlib.so` — Hamlib built by
  [hamlib-android](https://github.com/doodlecomms/hamlib-android).
- `tool/make_icon.py` — regenerates the launcher-icon assets from `assets/icon/GPS_UTC_icon.png`.
- `android/app/src/main/AndroidManifest.xml` — location + `SYSTEM_ALERT_WINDOW` +
  foreground-service permissions.
- `android/app/build.gradle.kts` — `minSdk` pinned to 24.

## Known limitations

- **`FOREGROUND_SERVICE_SPECIAL_USE`** (used by the overlay) needs a written
  justification for a Play Store listing. Fine for sideloading.
- The `gps_time_plugin` build applies the Kotlin Gradle Plugin, which prints a
  deprecation warning; a future Flutter may reject it until the plugin is
  updated. Builds fine today.
- The floating chip is **Android only** — there is no iOS equivalent to
  `SYSTEM_ALERT_WINDOW`.

## iOS later

The core clock has no Android-only assumptions outside `gps_time_controller.dart`'s
`AndroidSettings`, and the overlay is fully guarded behind `Platform.isAndroid`
(`flutter_overlay_window` ships no iOS code, so it's simply absent there).
`ios/Runner/Info.plist` already carries `NSLocationWhenInUseUsageDescription`.
To finish an iOS port: replace the `AndroidSettings(...)` in `forceGpsFix()` with
`AppleSettings(accuracy: LocationAccuracy.best)` (or branch on `Platform`), then
`flutter run` on iOS. Note iOS has no raw monotonic GPS time, so `gps_time_plugin`
there uses `CLLocation.timestamp` at fix receipt.

## Releasing

CI (`.github/workflows/ci.yml`) runs `dart format` check, `flutter analyze` and
`flutter test` on every push and PR.

To cut a release APK:

```bash
# bump `version:` in pubspec.yaml first, e.g. 1.1.0+4 -> 1.2.0+5
git tag v1.2.0
git push origin v1.2.0
```

`.github/workflows/release.yml` then builds `flutter build apk --release` and
attaches `gps-utc-clock.apk` to the GitHub Release. The name never changes, so
`releases/latest/download/gps-utc-clock.apk` always resolves to the newest build.
Only one APK is attached on purpose: with two, Obtainium asks users which one
to install.

Every release is signed with the same key, so Android and Obtainium can update
over the installed app. The workflow takes it from four repo secrets:
`ANDROID_KEYSTORE_BASE64` (the `.jks` file, base64), `ANDROID_KEYSTORE_PASSWORD`,
`ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD`. It refuses to publish if they are
missing or if the APK isn't signed with that key (SHA-256
`243e4493…eea51565`). Local release builds use `android/key.properties` if
present, otherwise the debug key. Lose the key and every user has to uninstall
once to update again, so keep a backup of it.

## License

MIT — see [LICENSE](LICENSE). Anyone may use, copy, change and redistribute
this code, including inside their own apps, free or paid.

The APK also contains **Hamlib** (`libhamlib.so`), which is LGPL-2.1-or-later
and is loaded as a separate shared library. Its source and build scripts are
at [doodlecomms/hamlib-android](https://github.com/doodlecomms/hamlib-android);
you may replace the library with your own build. USB serial support uses
[usb-serial-for-android](https://github.com/mik3y/usb-serial-for-android) (MIT).

