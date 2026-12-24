// SPDX-License-Identifier: MIT
// Part of GPS UTC Clock + WWV Decoder: https://github.com/doodlecomms/gps_utc_clock
/// A WWV / WWVH audio simulator: what an AM receiver tuned to the station
/// would output. Used by the tests and by the app's Practice mode, so the
/// whole decode path can be exercised with no radio.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'wwv_signal.dart';

class WwvSimulator {
  WwvSimulator({
    required this.sampleRate,
    required this.startWallUs,
    this.clockErrorS = 0,
    this.pathDelayS = 0,
    this.extraDelayS = 0,
    this.wwvAmp = 1.0,
    this.wwvhAmp = 0.0,
    this.wwvhPathDelayS = 0.012,
    this.noise = 0.2,
    this.bcdAmp = 0.5,
    this.voice = true,
    this.backgroundTones = true,
    this.fadeDepth = 0.0,
    this.fadePeriodS = 7.0,
    this.soundCardDriftPpm = 0.0,
    this.flipBcdBits = const {},
    int seed = 1,
  }) : _rng = math.Random(seed),
       _origin = startWallUs ~/ 1000000;

  final int sampleRate;

  /// Phone wall-clock time (µs since the epoch) at which sample 0 is taken.
  final int startWallUs;

  /// How far the phone clock is off: phone minus true time (+ = phone fast).
  final double clockErrorS;

  /// Sky-wave travel time from WWV, and radio + sound card delay.
  final double pathDelayS;
  final double extraDelayS;
  final double wwvAmp;
  final double wwvhAmp;
  final double wwvhPathDelayS;

  /// Standard deviation of the white noise (the tick is amplitude 1).
  final double noise;
  final double bcdAmp;
  final bool voice;
  final bool backgroundTones;

  /// Slow fading (QSB): 0 = none, 0.9 = drops to 10%.
  final double fadeDepth;
  final double fadePeriodS;

  /// The sound card's sample clock runs this many ppm fast against the
  /// phone clock (so samples are really taken a little faster than nominal).
  final double soundCardDriftPpm;

  /// Time code bits sent wrong, as if misread: the second of the minute to
  /// flip, for each frame counted from the first one made (frame number ->
  /// second). Frame 0 is the minute the recording starts in, usually only
  /// partly heard. For testing that one bad bit isn't trusted.
  final Map<int, int> flipBcdBits;

  final math.Random _rng;
  final int _origin; // whole epoch second the relative times are counted from
  final Map<int, List<String>> _bcdCache = {};
  double? _spareGauss;

  /// Phone wall-clock time (µs) at which sample [n] is taken: what an exact
  /// audio timestamp would report.
  int wallUsOfSample(int n) {
    final period = 1e6 / (sampleRate * (1 + soundCardDriftPpm * 1e-6));
    return startWallUs + (n * period).round();
  }

  /// [count] samples starting at sample index [start] (call with increasing
  /// starts to stream; the noise generator is shared).
  Float32List generate(int start, int count) {
    final out = Float32List(count);
    final startRel = (startWallUs - _origin * 1000000) / 1e6;
    final period = 1 / (sampleRate * (1 + soundCardDriftPpm * 1e-6));
    for (var k = 0; k < count; k++) {
      final n = start + k;
      // phone time of this sample, relative to _origin
      final tPhone = startRel + n * period;
      final tTrue = tPhone - clockErrorS;
      var v = 0.0;
      if (wwvAmp > 0) {
        v +=
            wwvAmp * _station(tTrue - pathDelayS - extraDelayS, WwvStation.wwv);
      }
      if (wwvhAmp > 0) {
        v +=
            wwvhAmp *
            _station(tTrue - wwvhPathDelayS - extraDelayS, WwvStation.wwvh);
      }
      if (noise > 0) v += noise * _gauss();
      out[k] = v;
    }
    return out;
  }

  /// One station's audio at emission time [u] (seconds after _origin).
  double _station(double u, WwvStation st) {
    final whole = u.floor();
    final f = u - whole; // fraction of the second
    final epochSecond = _origin + whole;
    final s = epochSecond % 60;
    final minuteStart = epochSecond - s;
    final minuteOfHour = (epochSecond ~/ 60) % 60;
    var v = 0.0;
    final fade = fadeDepth > 0
        ? 1 - fadeDepth * (0.5 + 0.5 * math.sin(2 * math.pi * u / fadePeriodS))
        : 1.0;

    // seconds tick (5 ms), none at :29 and :59; second :00 has the long tone
    if (s == 0) {
      if (f < kMinuteToneSeconds) {
        final hz = minuteOfHour == 0 ? kHourToneHz : st.tickHz;
        v += math.sin(2 * math.pi * hz * f);
      }
    } else if (f < kTickSeconds && !kNoTickSeconds.contains(s)) {
      v += math.sin(2 * math.pi * st.tickHz * f);
    }

    // 100 Hz BCD time code (quiet in the 40 ms around each tick)
    if (bcdAmp > 0 && f >= 0.03 && f < 0.99) {
      final sym = _bcdFrame(minuteStart)[s];
      final high = switch (sym) {
        'P' => 0.8,
        '1' => 0.5,
        '0' => 0.2,
        _ => 0.0,
      };
      final level = f < high ? 1.0 : 0.18; // ~15 dB lower between pulses
      v += bcdAmp * level * math.sin(2 * math.pi * kBcdHz * u);
    }

    // 500 / 600 Hz programme tones, alternate minutes, outside the tick zone
    if (backgroundTones && st == WwvStation.wwv && s >= 1 && s <= 44) {
      if (f >= 0.03 && f < 0.99) {
        final hz = (epochSecond ~/ 60).isEven ? 600.0 : 500.0;
        v += 0.4 * math.sin(2 * math.pi * hz * u);
      }
    }

    // voice announcement: harmonics of a wandering pitch, in syllables
    final inVoice = st == WwvStation.wwv
        ? (s >= 52 && s <= 58)
        : (s >= 45 && s <= 51);
    if (voice && inVoice && f >= 0.03 && f < 0.99) {
      final pitch = 150 + 35 * math.sin(2 * math.pi * 0.6 * u);
      final env = math.max(0.0, math.sin(2 * math.pi * 3.1 * u));
      var w = 0.0;
      for (var h = 1; h <= 18; h++) {
        w += math.sin(2 * math.pi * h * pitch * u + h) / math.pow(h, 0.6);
      }
      v += 0.35 * env * w;
    }
    return v * fade;
  }

  /// The 60 time code symbols ('0', '1', 'P', or '' for none) sent during the
  /// minute that starts at [minuteStart] (UTC epoch seconds).
  List<String> _bcdFrame(int minuteStart) {
    return _bcdCache.putIfAbsent(minuteStart, () {
      final t = DateTime.fromMillisecondsSinceEpoch(
        minuteStart * 1000,
        isUtc: true,
      );
      final dayOfYear = t.difference(DateTime.utc(t.year)).inDays + 1;
      final values = {
        'yearUnits': t.year % 10,
        'yearTens': (t.year % 100) ~/ 10 * 10,
        'minutes': t.minute,
        'hours': t.hour,
        'day': dayOfYear,
      };
      final frame = List<String>.filled(60, '0');
      frame[0] = '';
      for (final m in kMarkerSeconds) {
        frame[m] = 'P';
      }
      kBcdFields.forEach((name, bits) {
        // BCD digits, highest weight first
        var remaining = values[name]!;
        for (final (sec, weight) in bits.reversed) {
          if (remaining >= weight) {
            frame[sec] = '1';
            remaining -= weight;
          }
        }
      });
      final firstFrame = _bcdCache.keys.isEmpty
          ? minuteStart
          : _bcdCache.keys.reduce(math.min);
      final flip = flipBcdBits[(minuteStart - firstFrame) ~/ 60];
      if (flip != null) frame[flip] = frame[flip] == '1' ? '0' : '1';
      return frame;
    });
  }

  double _gauss() {
    final spare = _spareGauss;
    if (spare != null) {
      _spareGauss = null;
      return spare;
    }
    double u, v, s;
    do {
      u = _rng.nextDouble() * 2 - 1;
      v = _rng.nextDouble() * 2 - 1;
      s = u * u + v * v;
    } while (s >= 1 || s == 0);
    final m = math.sqrt(-2 * math.log(s) / s);
    _spareGauss = v * m;
    return u * m;
  }
}
