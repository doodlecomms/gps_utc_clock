// Decodes a real off-air WWV recording when one is available locally.
// Set WWV_REAL_WAV to a 16-bit mono PCM .wav (for example et-wwv's
// sample/wwv-capture.wav, https://github.com/thetechprepper/et-wwv), and
// WWV_REAL_START to the UTC time its first sample was taken (ISO 8601) if
// known; et-wwv's capture is known. The time code is only trusted when it
// agrees with the minute tone, so without a start time near the truth it
// stays unconfirmed: then only the ticks and minute tone are checked.
//
// A session saved by a debug build (files/wwv-last.wav + wwv-last.csv, see
// _SessionRecorder in wwv_controller.dart) replays with the phone's own
// buffer timestamps when WWV_REAL_CSV points at the .csv:
//   adb exec-out run-as com.k1jsc.gps_utc_clock.dev cat files/wwv-last.wav > s.wav
//   adb exec-out run-as com.k1jsc.gps_utc_clock.dev cat files/wwv-last.csv > s.csv
//   WWV_REAL_WAV=s.wav WWV_REAL_CSV=s.csv flutter test test/wwv_real_recording_test.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gps_utc_clock/wwv/wwv_decoder.dart';

(int, Float32List) readWav(String path) {
  final b = File(path).readAsBytesSync();
  final bd = ByteData.sublistView(b);
  var p = 12, rate = 0, channels = 1, bits = 16;
  while (p + 8 <= b.length) {
    final id = String.fromCharCodes(b.sublist(p, p + 4));
    final size = bd.getUint32(p + 4, Endian.little);
    if (id == 'fmt ') {
      channels = bd.getUint16(p + 10, Endian.little);
      rate = bd.getUint32(p + 12, Endian.little);
      bits = bd.getUint16(p + 22, Endian.little);
    } else if (id == 'data') {
      if (bits != 16) throw UnsupportedError('16-bit only');
      final frames = size ~/ (2 * channels);
      final out = Float32List(frames);
      for (var i = 0; i < frames; i++) {
        out[i] = bd.getInt16(p + 8 + i * 2 * channels, Endian.little) / 32768;
      }
      return (rate, out);
    }
    p += 8 + size + (size & 1);
  }
  throw FormatException('no data chunk in $path');
}

void main() {
  final path = Platform.environment['WWV_REAL_WAV'];
  final csv = Platform.environment['WWV_REAL_CSV'];
  test('real WWV recording', () {
    final (rate, x) = readWav(path!);
    final start = Platform.environment['WWV_REAL_START'];
    var t0 = start != null
        ? DateTime.parse(start).microsecondsSinceEpoch
        : path.endsWith('wwv-capture.wav')
        // et-wwv's capture: 18:01:00 UTC on 6 April 2026 is 35.36 s in
        ? DateTime.utc(2026, 4, 6, 18, 0, 24, 640).microsecondsSinceEpoch
        : DateTime.utc(2026, 1, 1).microsecondsSinceEpoch;
    final startKnown = start != null || path.endsWith('wwv-capture.wav');
    final dec = WwvDecoder(sampleRate: rate);
    if (csv != null) {
      // the phone's buffers, with its own wall-clock stamps
      final rows = File(
        csv,
      ).readAsLinesSync().skip(1).where((l) => l.isNotEmpty);
      var first = true;
      for (final row in rows) {
        final f = row.split(',');
        final start = int.parse(f[0]),
            n = int.parse(f[1]),
            wall = int.parse(f[2]);
        if (first) t0 = wall;
        first = false;
        dec.add(Float32List.sublistView(x, start, start + n), wall);
      }
    } else {
      final block = rate ~/ 10;
      for (var n = 0; n < x.length; n += block) {
        final end = n + block > x.length ? x.length : n + block;
        dec.add(
          Float32List.sublistView(x, n, end),
          t0 + (n * 1e6 / rate).round(),
        );
      }
    }
    final r = dec.analyse();
    // ignore: avoid_print
    print(
      'heard ${r.secondsHeard.toStringAsFixed(1)} s: ${r.summary()}\n'
      '  WWV tick ${r.wwv?.snr.toStringAsFixed(1)} (spread ${r.wwv?.spreadMs.toStringAsFixed(2)} ms, '
      '${r.wwv?.chunksUsed} chunks, drift ${r.wwv?.driftPpm.toStringAsFixed(1)} ppm), '
      'WWVH tick ${r.wwvh?.snr.toStringAsFixed(1)}; click ratio WWV ${r.wwv?.clickRatio.toStringAsFixed(2)} WWVH ${r.wwvh?.clickRatio.toStringAsFixed(2)}\n'
      '  minute ${r.minuteFound} hour ${r.hourTone} suspect ${r.minuteSuspect} time code: ${r.bcd} (unconfirmed ${r.bcdUnconfirmed})\n'
      '  error vs the start time ${r.clockErrorS.toStringAsFixed(4)} s, fraction ${r.fractionErrorS.toStringAsFixed(4)} s',
    );
    expect(r.ok, isTrue, reason: r.reason);
    expect(r.minuteFound, isTrue);
    if (csv != null) return; // a phone session: the numbers above are the point
    if (!startKnown) return; // the time code can't be confirmed
    expect(r.bcd, isNotNull, reason: 'time code not read');
    expect(r.clockErrorS.abs(), lessThan(0.05));
    // Where in the file the minute the time code names began: the true time
    // at the start of the file is t0 - error.
    final startTrueUs = t0 - (r.clockErrorS * 1e6).round();
    final toneAt = (r.bcd!.utc.microsecondsSinceEpoch - startTrueUs) / 1e6;
    // ignore: avoid_print
    print('  minute heard ${toneAt.toStringAsFixed(3)} s into the file');
    if (path.endsWith('wwv-capture.wav')) {
      // et-wwv's own detector puts this tone at 35.360 s (README)
      expect(toneAt, closeTo(35.36, 0.02));
    }
  }, skip: path == null ? 'set WWV_REAL_WAV to run' : false);
}
