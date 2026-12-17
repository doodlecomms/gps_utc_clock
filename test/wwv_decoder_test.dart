import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gps_utc_clock/rig/rig_control.dart';
import 'package:gps_utc_clock/wwv/wwv_decoder.dart';
import 'package:gps_utc_clock/wwv/wwv_signal.dart';
import 'package:gps_utc_clock/wwv/wwv_sim.dart';

/// Phone wall-clock start time used by most tests: 14:23:37.25 UTC.
final int _start = DateTime.utc(
  2026,
  12,
  17,
  14,
  23,
  37,
  250,
).microsecondsSinceEpoch;

/// Runs [seconds] of simulated audio through a decoder in 100 ms buffers,
/// each stamped with the time the simulator says its first sample was
/// taken (plus optional random timestamp jitter).
WwvResult decode(
  WwvSimulator sim,
  double seconds, {
  String grid = '',
  double extraDelayS = 0,
  double jitterMs = 0,
  int seed = 7,
}) {
  final dec = WwvDecoder(sampleRate: sim.sampleRate);
  final rng = math.Random(seed);
  final block = sim.sampleRate ~/ 10;
  final total = (seconds * sim.sampleRate).round();
  for (var n = 0; n < total; n += block) {
    final x = sim.generate(n, math.min(block, total - n));
    final jitter = jitterMs > 0
        ? ((rng.nextDouble() * 2 - 1) * jitterMs * 1000).round()
        : 0;
    dec.add(x, sim.wallUsOfSample(n) + jitter);
  }
  return dec.analyse(grid: grid, extraDelayS: extraDelayS);
}

void expectError(WwvResult r, double expected, {double tolMs = 3}) {
  expect(r.ok, isTrue, reason: r.reason);
  expect(
    (r.clockErrorS - expected).abs() * 1000,
    lessThan(tolMs),
    reason: 'got ${r.clockErrorS}, wanted $expected',
  );
}

void main() {
  test('clean signal: fraction and whole seconds from the minute tone', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: 0.215,
    );
    final r = decode(sim, 75);
    expectError(r, 0.215);
    expect(r.minuteFound, isTrue);
    expect(r.check, isNot(WwvCheck.fraction));
    expect(r.station, WwvStation.wwv);
    expect(r.snr, greaterThan(20));
  });

  test('phone clock 1.3 s slow', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: -1.3,
    );
    expectError(decode(sim, 75), -1.3);
  });

  test('error past 30 s needs the time code', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: 45.12,
    );
    final r = decode(sim, 135);
    expectError(r, 45.12);
    expect(r.check, WwvCheck.date);
    expect(r.bcd, isNotNull);
  });

  test('time code reads the right minute, hour and day', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: -187.5,
    );
    final r = decode(sim, 135);
    expectError(r, -187.5);
    expect(r.check, WwvCheck.date);
    final bcd = r.bcd!;
    // the minute heard is the next :00 after the true start (14:26:44.75 true)
    expect(bcd.year, 2026);
    expect(bcd.dayOfYear, 351);
    expect(bcd.hour, 14);
    expect([27, 28], contains(bcd.minute));
  });

  test('weak signal still decodes, more loosely', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: 0.4,
      noise: 1.5,
    );
    final r = decode(sim, 100);
    expectError(r, 0.4, tolMs: 8);
  });

  test('fading signal', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: -0.08,
      noise: 0.5,
      fadeDepth: 0.85,
    );
    expectError(decode(sim, 90), -0.08, tolMs: 5);
  });

  test('noise alone gives no result', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      wwvAmp: 0,
      noise: 1.0,
    );
    final r = decode(sim, 60);
    expect(r.ok, isFalse);
    expect(r.wwv!.snr, lessThan(kMinTickSnr));
  });

  test('WWVH alone is used, with its 1200 Hz ticks', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: 0.33,
      wwvAmp: 0,
      wwvhAmp: 1,
      wwvhPathDelayS: 0,
    );
    final r = decode(sim, 75);
    expectError(r, 0.33);
    expect(r.station, WwvStation.wwvh);
  });

  test('WWV preferred when both stations are heard', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: 0.12,
      wwvAmp: 1,
      wwvhAmp: 0.6,
    );
    final r = decode(sim, 75);
    expectError(r, 0.12);
    expect(r.station, WwvStation.wwv);
  });

  test('sound card running 80 ppm fast is absorbed by the timestamp fit', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: 0.05,
      soundCardDriftPpm: 80,
    );
    expectError(decode(sim, 90), 0.05);
  });

  test('jittery buffer timestamps average out', () {
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: -0.6,
    );
    expectError(decode(sim, 90, jitterMs: 4), -0.6);
  });

  test('48 kHz input is decimated and still exact', () {
    final sim = WwvSimulator(
      sampleRate: 48000,
      startWallUs: _start,
      clockErrorS: 0.271,
    );
    expectError(decode(sim, 75), 0.271);
  });

  test('top of the hour: 1500 Hz hour tone found', () {
    final top = DateTime.utc(2026, 12, 17, 14, 59, 40).microsecondsSinceEpoch;
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: top,
      clockErrorS: 0.02,
    );
    final r = decode(sim, 60);
    expectError(r, 0.02);
    expect(r.minuteFound, isTrue);
    expect(r.hourTone, isTrue);
  });

  test('path delay from the grid square and the calibration delay', () {
    final path = pathDelaySeconds('FN31', WwvStation.wwv);
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: _start,
      clockErrorS: 0.1,
      pathDelayS: path,
      extraDelayS: 0.035,
    );
    final r = decode(sim, 75, grid: 'FN31', extraDelayS: 0.035);
    expectError(r, 0.1);
    expect(r.pathDelayS, closeTo(path, 1e-9));
  });

  test('voice announcements are not taken for the minute tone', () {
    // start just after a minute so the first loud thing heard is the voice
    final s = DateTime.utc(2026, 12, 17, 14, 24, 5).microsecondsSinceEpoch;
    final sim = WwvSimulator(
      sampleRate: 8000,
      startWallUs: s,
      clockErrorS: 1.7,
    );
    final r = decode(sim, 70);
    expectError(r, 1.7);
    expect(r.minuteFound, isTrue);
  });

  test('too short a recording says so', () {
    final sim = WwvSimulator(sampleRate: 8000, startWallUs: _start);
    final r = decode(sim, 5);
    expect(r.ok, isFalse);
    expect(r.reason, contains('need'));
  });

  group('grid squares', () {
    test('position to grid: known squares', () {
      // ARRL HQ, Newington CT
      expect(latLonToGrid(41.7147, -72.7272), 'FN31pr');
      // WWV, Fort Collins CO
      expect(latLonToGrid(40.678, -105.047), 'DN70lq');
      // Southern and eastern hemispheres (Sydney)
      expect(latLonToGrid(-33.8688, 151.2093), 'QF56od');
      // Edges stay inside the grid
      expect(latLonToGrid(90, 180), 'AR09ax');
      expect(latLonToGrid(-90, -180), 'AA00aa');
    });

    test('position to grid and back lands in the same subsquare', () {
      for (final (lat, lon) in [
        (41.7, -72.7),
        (21.99, -159.76),
        (51.5, -0.12),
        (-33.9, 151.2),
        (0.0, 0.0),
      ]) {
        final g = latLonToGrid(lat, lon);
        final c = gridToLatLon(g)!;
        expect((c.$1 - lat).abs(), lessThan(1 / 48 + 1e-9), reason: g);
        expect((c.$2 - lon).abs(), lessThan(1 / 24 + 1e-9), reason: g);
      }
    });

    test('FN31 is in Connecticut', () {
      final p = gridToLatLon('FN31')!;
      expect(p.$1, closeTo(41.5, 0.01));
      expect(p.$2, closeTo(-73, 0.01));
    });
    test('6-character square', () {
      final p = gridToLatLon('fn31pr')!;
      expect(p.$1, closeTo(41.729, 0.01));
      expect(p.$2, closeTo(-72.708, 0.01));
    });
    test('not a grid square', () {
      expect(gridToLatLon('hello'), isNull);
      expect(gridToLatLon('ZZ99'), isNull);
      expect(pathDelaySeconds('', WwvStation.wwv), 0);
    });
    test('path delay from the East Coast is around 10 ms', () {
      final d = pathDelaySeconds('FN31', WwvStation.wwv) * 1000;
      expect(d, inInclusiveRange(7, 13));
    });
  });

  test('the QMX tunes only ham bands, so no WWV frequency is reachable', () {
    final qmx = kHamBandOnlyRadios[kRigModelQmx]!;
    for (final hz in kWwvFrequenciesHz) {
      expect(RigControl.covers(qmx, hz), isFalse, reason: '$hz');
    }
    expect(RigControl.covers(qmx, 3573000), isTrue);
    expect(RigControl.covers(const [], 10000000), isTrue); // unknown: allow
  });

  test('a click once a second is not taken for a tick', () {
    // A DigiRig-style interface: faint hiss, plus a 2-sample click at the same
    // point every second (serial traffic leaking into the sound card).
    const fs = 8000;
    final rnd = math.Random(7);
    final dec = WwvDecoder(sampleRate: fs);
    const startUs = 1797525877000000;
    for (var c = 0; c < 60 * 10; c++) {
      final buf = Float32List(fs ~/ 10);
      for (var i = 0; i < buf.length; i++) {
        final n = c * buf.length + i;
        buf[i] = (rnd.nextDouble() - 0.5) * 0.02;
        final ph = n % fs;
        if (ph == 7040) buf[i] += 0.6;
        if (ph == 7041) buf[i] -= 0.4;
      }
      dec.add(buf, startUs + c * 100000);
    }
    final r = dec.analyse();
    expect(r.ok, isFalse, reason: r.summary());
    expect(r.reason, contains('click'));
  });
}
