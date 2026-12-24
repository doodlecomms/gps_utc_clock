// SPDX-License-Identifier: MIT
// Part of GPS UTC Clock + WWV Decoder: https://github.com/doodlecomms/gps_utc_clock
/// WWV / WWVH decoder: finds the seconds ticks, the minute tone and the
/// 100 Hz BCD time code in receiver audio, and works out how far the phone
/// clock is from UTC.
///
/// Streaming: feed audio with [WwvDecoder.add] as it arrives (each buffer
/// with the phone wall-clock time of its first sample) and call
/// [WwvDecoder.analyse] whenever a fresh estimate is wanted. Pure Dart, no
/// Flutter, so it runs in tests on simulated audio (see wwv_sim.dart).
///
/// How the time is worked out (signal details in wwv_signal.dart):
///  * the 5 ms tick envelope is folded over the phone's own seconds, in 10 s
///    chunks; the peak of each fold says where in the phone's second the
///    tick arrives, and a straight line through the chunks absorbs any drift
///    between the phone clock and WWV. That gives the fraction of a second.
///  * the 800 ms tone marks second :00, which pins the whole seconds to the
///    nearest minute (a clock 45 s fast would look 15 s slow).
///  * the BCD time code names the minute, which pins everything else.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'wwv_signal.dart';

/// Tick strength (signal-to-noise of the folded tick) needed to trust it.
/// Noise alone scores about 4-5.
const double kMinTickSnr = 8.0;

/// A "tick" that is nearly as loud at [kClickCheckHz] (a frequency WWV
/// never uses) as at the tick frequency is a click, not a tick: a USB sound
/// card picking up its own serial traffic, say. A real 5 ms tone leaks about
/// 2% there (real recordings: 0.00-0.06); clicks on a DigiRig measured
/// 0.19-0.38.
const double kClickCheckHz = 1700;
const double kMaxClickRatio = 0.12;

/// Below this input level there is no audio to speak of.
const double kSilentDbfs = -65;

/// Fold chunks that disagree by more than this are left out.
const double kMaxSpreadMs = 4.0;
const int _chunkSeconds = 10;
const int _foldBins = 1000; // 1 ms bins across the second
const int _lowRate = 200; // tone / BCD envelopes are kept at 5 ms steps

/// How well the result was checked.
enum WwvCheck {
  /// Only the fraction of a second is known (no minute tone heard yet).
  fraction,

  /// Whole seconds from the minute tone (assumes the clock is within ±30 s).
  seconds,

  /// The time code was read too: minutes, hours and date confirmed.
  date,
}

class TickFit {
  TickFit(this.station);
  final WwvStation station;
  double snr = 0;

  /// Unwrapped arrival phase of the tick's start, in seconds after the
  /// phone's whole second, as a straight line in phone time:
  /// phase(t) = phaseAtZero + slope * t  (t in seconds after the decoder's
  /// origin second).
  double phaseAtZero = double.nan;
  double slope = 0;
  double spreadMs = double.nan;
  int chunksUsed = 0;

  /// Height of the same spike at [kClickCheckHz] relative to the tick
  /// frequency: ~0 for a real tick, ~1 for a click.
  double clickRatio = 0;
  bool get clicks => clickRatio > kMaxClickRatio;
  bool ok = false;
  double get driftPpm => slope * 1e6;
  double phaseAt(double t) => phaseAtZero + slope * t;
}

class WwvBcd {
  const WwvBcd({
    required this.year,
    required this.dayOfYear,
    required this.hour,
    required this.minute,
  });
  final int year;
  final int dayOfYear;
  final int hour;
  final int minute;

  /// UTC start of the minute the code names.
  DateTime get utc => DateTime.utc(
    year,
  ).add(Duration(days: dayOfYear - 1, hours: hour, minutes: minute));

  @override
  String toString() =>
      '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')} UTC, '
      'day $dayOfYear of $year';
}

class WwvResult {
  bool ok = false;
  String reason = '';
  WwvStation station = WwvStation.wwv;
  double snr = 0;
  double spreadMs = double.nan;

  /// Phone clock minus true UTC, in seconds (+ = phone fast), at the end of
  /// the recording.
  double clockErrorS = double.nan;
  double fractionErrorS = double.nan;
  WwvCheck check = WwvCheck.fraction;
  bool minuteFound = false;
  bool minuteSuspect = false;
  bool hourTone = false;
  WwvBcd? bcd;

  /// A time code frame was read, but nothing confirmed it: it named a
  /// different minute from the minute tone and no second frame agreed. The
  /// time code has no parity, so one misread bit can name another minute,
  /// hour or even year; such a frame isn't used.
  bool bcdUnconfirmed = false;
  double pathDelayS = 0;
  double secondsHeard = 0;
  TickFit? wwv;
  TickFit? wwvh;

  /// The correction to add to the phone clock to get UTC.
  double get correctionS => -clockErrorS;

  String summary() {
    if (!ok) return 'No result: $reason';
    final ms = (clockErrorS.abs() * 1000).round();
    return 'Phone clock $ms ms ${clockErrorS >= 0 ? 'fast' : 'slow'} '
        '(${station.label}, ${check.name}, tick ${snr.toStringAsFixed(0)})';
  }
}

/// Complex demodulator at one tone frequency with a boxcar (moving average)
/// of [window] samples. Keeps the magnitude, either at every sample or every
/// [decimate] samples.
class _ToneEnvelope {
  _ToneEnvelope(
    int fs,
    double hz,
    this.window, {
    this.decimate = 1,
    required int capacity,
    this.squared = false,
  }) : _cos = Float64List(_period(fs, hz)),
       _sin = Float64List(_period(fs, hz)),
       _re = Float64List(window),
       _im = Float64List(window),
       data = Float32List(capacity ~/ decimate + 1) {
    for (var n = 0; n < _cos.length; n++) {
      final a = 2 * math.pi * hz * n / fs;
      _cos[n] = math.cos(a);
      _sin[n] = -math.sin(a);
    }
  }

  static int _period(int fs, double hz) {
    final f = hz.round();
    int gcd(int a, int b) => b == 0 ? a : gcd(b, a % b);
    return fs ~/ gcd(fs, f);
  }

  final int window;
  final int decimate;
  final bool squared;
  final Float64List _cos, _sin, _re, _im;
  final Float32List data;
  int length = 0; // values stored
  double _sr = 0, _si = 0;
  int _pos = 0, _seen = 0, _phase = 0;

  /// Sample index whose window centre value data[j] belongs to.
  double centreOf(int j) => j * decimate + (decimate - 1) - (window - 1) / 2;

  void push(double x) {
    final r = x * _cos[_phase], i = x * _sin[_phase];
    _phase = _phase + 1 == _cos.length ? 0 : _phase + 1;
    _sr += r - _re[_pos];
    _si += i - _im[_pos];
    _re[_pos] = r;
    _im[_pos] = i;
    _pos = _pos + 1 == window ? 0 : _pos + 1;
    _seen++;
    if (_seen % 65536 == 0) _resum(); // keep rounding error from building up
    if (_seen % decimate == 0 && length < data.length) {
      final m2 = (_sr * _sr + _si * _si) / (window * window);
      data[length++] = squared ? m2 : math.sqrt(m2);
    }
  }

  void _resum() {
    _sr = 0;
    _si = 0;
    for (var k = 0; k < window; k++) {
      _sr += _re[k];
      _si += _im[k];
    }
  }
}

class WwvDecoder {
  WwvDecoder({required int sampleRate, this.maxSeconds = 200})
    : inputRate = sampleRate,
      _decim = sampleRate > 12000 ? sampleRate ~/ 8000 : 1 {
    fs = inputRate ~/ _decim;
    final cap = fs * maxSeconds;
    final lowDecim = math.max(1, fs ~/ _lowRate);
    int win(double s) => math.max(1, (s * fs).round());
    _tick = {
      WwvStation.wwv: _ToneEnvelope(
        fs,
        kWwvTickHz,
        win(kTickSeconds),
        capacity: cap,
        squared: true,
      ),
      WwvStation.wwvh: _ToneEnvelope(
        fs,
        kWwvhTickHz,
        win(kTickSeconds),
        capacity: cap,
        squared: true,
      ),
    };
    _tone = {
      WwvStation.wwv: _ToneEnvelope(
        fs,
        kWwvTickHz,
        win(0.05),
        decimate: lowDecim,
        capacity: cap,
      ),
      WwvStation.wwvh: _ToneEnvelope(
        fs,
        kWwvhTickHz,
        win(0.05),
        decimate: lowDecim,
        capacity: cap,
      ),
    };
    _click = _ToneEnvelope(
      fs,
      kClickCheckHz,
      win(kTickSeconds),
      capacity: cap,
      squared: true,
    );
    _hour = _ToneEnvelope(
      fs,
      kHourToneHz,
      win(0.05),
      decimate: lowDecim,
      capacity: cap,
    );
    _bcd = _ToneEnvelope(
      fs,
      kBcdHz,
      win(0.04),
      decimate: lowDecim,
      capacity: cap,
    );
  }

  final int inputRate;
  final int maxSeconds;
  final int _decim;

  /// Rate the decoder works at (the input, decimated to ~8 kHz if faster).
  late final int fs;
  late final Map<WwvStation, _ToneEnvelope> _tick;
  late final Map<WwvStation, _ToneEnvelope> _tone;
  late final _ToneEnvelope _click;
  late final _ToneEnvelope _hour;
  late final _ToneEnvelope _bcd;

  int _n = 0; // samples consumed (at fs)
  int _inputCount = 0; // samples received (at inputRate)
  double _decimAcc = 0;
  int _decimFill = 0;
  double _dcEstimate = 0;
  double _levelSq = 0; // recent mean square, for the input meter

  // timing anchors: (sample index at fs, phone wall clock µs)
  final List<double> _anchorIdx = [];
  final List<double> _anchorWall = [];
  int? _originUs; // whole epoch second the relative times are counted from

  bool get full => _n >= fs * maxSeconds;
  double get secondsHeard => _n / fs;

  /// Input level, dB relative to full scale (samples in ±1).
  double get levelDbfs => 10 * math.log(_levelSq + 1e-12) / math.ln10;

  /// Feed [samples] (any scale, ±1 nominal) whose first sample was taken at
  /// phone wall-clock time [firstSampleWallUs] (µs since the epoch).
  void add(Float32List samples, int firstSampleWallUs) {
    if (full || samples.isEmpty) return;
    _originUs ??= (firstSampleWallUs ~/ 1000000) * 1000000;
    // Anchor this buffer's timestamp to decimated sample m (the block that
    // input sample g0 falls in): block m is the mean of input samples
    // m*D .. m*D+D-1, so its centre is (m*D + (D-1)/2 - g0) inputs from here.
    final g0 = _inputCount;
    final m = g0 ~/ _decim;
    final usPerInput = 1e6 / inputRate;
    _anchorIdx.add(m.toDouble());
    _anchorWall.add(
      firstSampleWallUs -
          _originUs! +
          (m * _decim + (_decim - 1) / 2 - g0) * usPerInput,
    );
    var sq = 0.0;
    for (final s in samples) {
      _inputCount++;
      sq += s * s;
      if (_decim == 1) {
        _push(s);
      } else {
        _decimAcc += s;
        if (++_decimFill == _decim) {
          _push(_decimAcc / _decim);
          _decimAcc = 0;
          _decimFill = 0;
        }
      }
      if (full) break;
    }
    final ms = sq / samples.length;
    _levelSq = _levelSq == 0 ? ms : 0.7 * _levelSq + 0.3 * ms;
  }

  void _push(double x) {
    // remove DC (slow high-pass) so the 100 Hz demodulator isn't swamped
    _dcEstimate += (x - _dcEstimate) * 0.001;
    final v = x - _dcEstimate;
    _tick[WwvStation.wwv]!.push(v);
    _tick[WwvStation.wwvh]!.push(v);
    _click.push(v);
    _tone[WwvStation.wwv]!.push(v);
    _tone[WwvStation.wwvh]!.push(v);
    _hour.push(v);
    _bcd.push(v);
    _n++;
  }

  // ---------------------------------------------------------------- timing

  /// Straight-line fit of phone time (seconds after the origin) against
  /// sample index, from the buffer timestamps. Jitter in the timestamps
  /// averages out; a sound card running a little fast or slow is absorbed.
  ({double a, double b, double residualMs}) _timing() {
    final nominal = 1 / fs;
    final n = _anchorIdx.length;
    if (n == 0) return (a: 0.0, b: nominal, residualMs: 0.0);
    if (n < 3) {
      return (
        a: _anchorWall[0] / 1e6 - _anchorIdx[0] * nominal,
        b: nominal,
        residualMs: 0.0,
      );
    }
    var keep = List<bool>.filled(n, true);
    var a = 0.0, b = nominal, rms = 0.0;
    for (var pass = 0; pass < 2; pass++) {
      var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, m = 0;
      final x0 = _anchorIdx[0], y0 = _anchorWall[0] / 1e6;
      for (var k = 0; k < n; k++) {
        if (!keep[k]) continue;
        final x = _anchorIdx[k] - x0, y = _anchorWall[k] / 1e6 - y0;
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
        m++;
      }
      final den = m * sxx - sx * sx;
      if (m < 3 || den <= 0) break;
      b = (m * sxy - sx * sy) / den;
      final a0 = (sy - b * sx) / m;
      a = y0 + a0 - b * x0;
      var ss = 0.0;
      final res = <double>[];
      for (var k = 0; k < n; k++) {
        final r = _anchorWall[k] / 1e6 - (a + b * _anchorIdx[k]);
        res.add(r);
        if (keep[k]) ss += r * r;
      }
      rms = math.sqrt(ss / m);
      // drop wild timestamps (a scheduling hiccup) and fit again
      final limit = math.max(3 * rms, 0.002);
      keep = [for (final r in res) r.abs() <= limit];
    }
    // a slope far from nominal means the timestamps are nonsense: trust fs
    if ((b / nominal - 1).abs() > 0.01) {
      b = nominal;
      var s = 0.0;
      for (var k = 0; k < n; k++) {
        s += _anchorWall[k] / 1e6 - b * _anchorIdx[k];
      }
      a = s / n;
    }
    return (a: a, b: b, residualMs: rms * 1000);
  }

  // ----------------------------------------------------------------- ticks

  /// Phone seconds (relative to the origin) whose 1-second span is entirely
  /// covered by the recording.
  (int first, int last) _fullSeconds(
    ({double a, double b, double residualMs}) tm,
  ) {
    final t0 = tm.a, t1 = tm.a + tm.b * (_n - 1);
    return (t0.ceil(), t1.floor() - 1);
  }

  /// Seconds that are mostly long tone or speech at [hz] (the minute tone,
  /// voice announcements): left out of the tick fold so they can't pull it.
  Set<int> _loudSeconds(
    _ToneEnvelope env,
    ({double a, double b, double residualMs}) tm,
    int first,
    int last,
  ) {
    final levels = <int, double>{};
    for (var k = first; k <= last; k++) {
      final m = _meanLow(env, tm, k + 0.05, k + 0.95);
      if (m != null) levels[k] = m;
    }
    if (levels.length < 5) return {};
    final sorted = levels.values.toList()..sort();
    final median = sorted[sorted.length ~/ 2];
    return {
      for (final e in levels.entries)
        if (e.value > 3 * median + 1e-9) e.key,
    };
  }

  /// Folds the tick envelope over phone seconds [first, last] (inclusive),
  /// skipping [skip]. Returns mean energy in 1 ms bins (tick centre times).
  Float64List _fold(
    _ToneEnvelope env,
    ({double a, double b, double residualMs}) tm,
    int first,
    int last,
    Set<int> skip,
  ) {
    final sum = Float64List(_foldBins);
    final cnt = Int32List(_foldBins);
    // sample-index range for this span of phone time
    final w2 = (env.window - 1) / 2;
    var j0 = ((first - tm.a) / tm.b + w2).floor();
    var j1 = ((last + 1 - tm.a) / tm.b + w2).ceil();
    j0 = math.max(j0, env.window - 1);
    j1 = math.min(j1, env.length - 1);
    for (var j = j0; j <= j1; j++) {
      final t = tm.a + tm.b * (j - w2);
      final k = t.floor();
      if (k < first || k > last || skip.contains(k)) continue;
      var bin = ((t - k) * _foldBins).floor();
      if (bin >= _foldBins) bin = _foldBins - 1;
      sum[bin] += env.data[j];
      cnt[bin]++;
    }
    for (var i = 0; i < _foldBins; i++) {
      sum[i] = cnt[i] > 0 ? sum[i] / cnt[i] : 0;
    }
    return sum;
  }

  /// Peak position (seconds, tick centre) and SNR of a fold.
  (double phase, double snr) _peak(Float64List fold) {
    var best = 0;
    for (var i = 1; i < fold.length; i++) {
      if (fold[i] > fold[best]) best = i;
    }
    final n = fold.length;
    final a = fold[(best - 1 + n) % n],
        b = fold[best],
        c = fold[(best + 1) % n];
    final d = a - 2 * b + c;
    final frac = d != 0 ? 0.5 * (a - c) / d : 0.0;
    final phase = ((best + 0.5 + frac) / n);
    // noise: everything more than 50 ms from the peak
    final away = <double>[];
    for (var i = 0; i < n; i++) {
      var dist = (i - best).abs();
      dist = math.min(dist, n - dist);
      if (dist > n * 0.05) away.add(fold[i]);
    }
    away.sort();
    final median = away[away.length ~/ 2];
    var mean = 0.0;
    for (final v in away) {
      mean += v;
    }
    mean /= away.length;
    var varSum = 0.0;
    for (final v in away) {
      varSum += (v - mean) * (v - mean);
    }
    final std = math.sqrt(varSum / away.length);
    final snr = std > 0 ? (b - median) / std : 0.0;
    return (phase, snr);
  }

  TickFit _fitTicks(
    WwvStation st,
    ({double a, double b, double residualMs}) tm,
  ) {
    final fit = TickFit(st);
    final (first, last) = _fullSeconds(tm);
    if (last - first + 1 < _chunkSeconds) return fit;
    final skip = _loudSeconds(_tone[st]!, tm, first, last);
    final env = _tick[st]!;

    // strength over everything heard so far (also what the live meter shows)
    final all = _fold(env, tm, first, last, skip);
    fit.snr = _peak(all).$2;
    fit.clickRatio = _clickRatio(all, _fold(_click, tm, first, last, skip));

    final times = <double>[], phases = <double>[];
    for (var c = first; c + _chunkSeconds - 1 <= last; c += _chunkSeconds) {
      final (p, snr) = _peak(_fold(env, tm, c, c + _chunkSeconds - 1, skip));
      if (snr < kMinTickSnr) continue;
      times.add(c + _chunkSeconds / 2);
      phases.add(p - kTickSeconds / 2); // centre -> start of the tick
    }
    final chunks = (last - first + 1) ~/ _chunkSeconds;
    if (times.isEmpty || times.length < math.max(1, chunks ~/ 2)) return fit;

    // unwrap around the median so chunks either side of the boundary agree
    final sorted = [...phases]..sort();
    final ref = sorted[sorted.length ~/ 2];
    var p = [for (final x in phases) ref + _wrap(x - ref, 1)];
    var t = [...times];
    var (icpt, slope, spread) = _line(t, p);
    if (t.length >= 3) {
      // drop chunks far off the line and fit again
      final keep = <int>[
        for (var i = 0; i < t.length; i++)
          if ((p[i] - (icpt + slope * t[i])).abs() <=
              math.max(kMaxSpreadMs / 1000, 3 * spread))
            i,
      ];
      if (keep.length >= 3 && keep.length < t.length) {
        t = [for (final i in keep) t[i]];
        p = [for (final i in keep) p[i]];
        (icpt, slope, spread) = _line(t, p);
      }
    }
    // a slope of more than 50 ppm isn't a real clock: average instead
    if (slope.abs() > 50e-6) {
      slope = 0;
      icpt = p.reduce((x, y) => x + y) / p.length;
    }
    fit.phaseAtZero = icpt;
    fit.slope = slope;
    fit.spreadMs = spread * 1000;
    fit.chunksUsed = t.length;
    fit.ok =
        fit.snr >= kMinTickSnr && fit.spreadMs <= kMaxSpreadMs && !fit.clicks;
    return fit;
  }

  /// How tall the spike in [tickFold] is in [offFold] (same bins), each
  /// measured above its own median.
  static double _clickRatio(Float64List tickFold, Float64List offFold) {
    var best = 0;
    for (var i = 1; i < tickFold.length; i++) {
      if (tickFold[i] > tickFold[best]) best = i;
    }
    double median(Float64List f) =>
        (Float64List.fromList(f)..sort())[f.length ~/ 2];
    final on = tickFold[best] - median(tickFold);
    if (on <= 0) return 0;
    // the click can be a bin or two either side
    var off = 0.0;
    for (var d = -2; d <= 2; d++) {
      off = math.max(
        off,
        offFold[(best + d + offFold.length) % offFold.length],
      );
    }
    return math.max(0, off - median(offFold)) / on;
  }

  /// Least-squares line y = a + b x; returns (a, b, residual std).
  static (double, double, double) _line(List<double> x, List<double> y) {
    final n = x.length;
    if (n == 1) return (y[0], 0, 0);
    final mx = x.reduce((a, b) => a + b) / n,
        my = y.reduce((a, b) => a + b) / n;
    var sxx = 0.0, sxy = 0.0;
    for (var i = 0; i < n; i++) {
      sxx += (x[i] - mx) * (x[i] - mx);
      sxy += (x[i] - mx) * (y[i] - my);
    }
    final b = sxx > 0 ? sxy / sxx : 0.0;
    final a = my - b * mx;
    var ss = 0.0;
    for (var i = 0; i < n; i++) {
      final r = y[i] - (a + b * x[i]);
      ss += r * r;
    }
    return (a, b, math.sqrt(ss / n));
  }

  static double _wrap(double v, double period) =>
      (v + period / 2) % period - period / 2;

  /// Mean of a low-rate envelope over phone time [t0, t1] (relative seconds).
  double? _meanLow(
    _ToneEnvelope env,
    ({double a, double b, double residualMs}) tm,
    double t0,
    double t1,
  ) {
    // data[j] has its window centre at sample centreOf(j) = j*D + D-1 - (w-1)/2
    final d = env.decimate, w2 = (env.window - 1) / 2;
    final s0 = (t0 - tm.a) / tm.b, s1 = (t1 - tm.a) / tm.b;
    final j0 = ((s0 - (d - 1) + w2) / d).ceil();
    final j1 = ((s1 - (d - 1) + w2) / d).floor();
    if (j0 < 0 || j1 >= env.length || j1 < j0) return null;
    // the boxcar needs a full window behind it
    if (env.centreOf(j0) < w2) return null;
    var s = 0.0;
    for (var j = j0; j <= j1; j++) {
      s += env.data[j];
    }
    return s / (j1 - j0 + 1);
  }

  /// Peak of the full-rate tick envelope near phone time [t] (relative s):
  /// (tick level, quiet level just after) or null.
  (double, double)? _tickLevel(
    _ToneEnvelope env,
    ({double a, double b, double residualMs}) tm,
    double t,
  ) {
    final w2 = (env.window - 1) / 2;
    int idx(double tt) => ((tt - tm.a) / tm.b + w2).round();
    final a = idx(t - 0.002),
        b = idx(t + 0.009),
        q0 = idx(t + 0.015),
        q1 = idx(t + 0.026);
    if (a < env.window || q1 >= env.length) return null;
    var tick = 0.0, quiet = 0.0;
    for (var j = a; j <= b; j++) {
      tick = math.max(tick, env.data[j].toDouble());
    }
    for (var j = q0; j <= q1; j++) {
      quiet = math.max(quiet, env.data[j].toDouble());
    }
    return (tick, quiet);
  }

  // ---------------------------------------------------- minute tone and BCD

  /// The 800 ms tone is one steady tone that then stops: steady through
  /// 50-750 ms and quiet at 850-950 ms. Speech is neither.
  bool _looksLikeMinuteTone(
    _ToneEnvelope env,
    ({double a, double b, double residualMs}) tm,
    double tick,
  ) {
    final parts = <double>[];
    for (final (x, y) in [
      (0.05, 0.22),
      (0.22, 0.39),
      (0.39, 0.56),
      (0.56, 0.75),
    ]) {
      final m = _meanLow(env, tm, tick + x, tick + y);
      if (m == null) return false;
      parts.add(m);
    }
    final after = _meanLow(env, tm, tick + 0.85, tick + 0.95);
    if (after == null) return false;
    final top = parts.reduce(math.max);
    final mean = parts.reduce((a, b) => a + b) / parts.length;
    return parts.reduce(math.min) >= 0.4 * top && after <= 0.35 * mean;
  }

  /// False only if the ticks clearly show this can't be second :00: WWV
  /// leaves out the ticks at :59 (just before the tone) and :29. Only judged
  /// when the neighbouring ticks stand out, so fading never rejects a minute.
  bool _missingTicksOk(
    TickFit fit,
    ({double a, double b, double residualMs}) tm,
    int k,
  ) {
    final env = _tick[fit.station]!;
    var present = 0, absent = 0;
    for (final gap in [k - 1, k + 29]) {
      final here = _tickLevel(env, tm, gap + fit.phaseAt(gap.toDouble()));
      if (here == null) continue;
      final around = <(double, double)>[];
      for (final g in [gap - 3, gap - 2, gap + 2, gap + 3]) {
        if (g == k || g == k - 1) continue;
        final v = _tickLevel(env, tm, g + fit.phaseAt(g.toDouble()));
        if (v != null) around.add(v);
      }
      if (around.length < 2) continue;
      final ticks = [for (final v in around) v.$1]..sort();
      final quiets = [for (final v in around) v.$2]..sort();
      final tick = ticks[ticks.length ~/ 2], quiet = quiets[quiets.length ~/ 2];
      if (tick < 3 * quiet) continue; // too weak to tell
      if (here.$1 > quiet + 0.5 * (tick - quiet)) {
        present++;
      } else {
        absent++;
      }
    }
    return !(present > 0 && absent == 0);
  }

  /// Every phone second (relative) at which a second :00 was heard, with
  /// whether it carried the 1500 Hz hour tone, best first. Only minutes that
  /// agree with the best one (60 s apart) are kept.
  List<(int, bool)> _findMinutes(
    TickFit fit,
    ({double a, double b, double residualMs}) tm,
  ) {
    final (first, last) = _fullSeconds(tm);
    final keys = <int>[];
    final minute = <double>[], hour = <double>[];
    for (var k = first; k <= last; k++) {
      final tick = k + fit.phaseAt(k.toDouble());
      final m = _meanLow(_tone[fit.station]!, tm, tick + 0.03, tick + 0.75);
      final h = _meanLow(_hour, tm, tick + 0.03, tick + 0.75);
      if (m == null || h == null) continue;
      keys.add(k);
      minute.add(m);
      hour.add(h);
    }
    if (keys.length < 3) return const [];
    final found = <(double, int, bool)>[];
    for (final (levels, isHour, env) in [
      (minute, false, _tone[fit.station]!),
      (hour, true, _hour),
    ]) {
      final sorted = [...levels]..sort();
      final floor = math.max(sorted[sorted.length ~/ 2], 1e-12);
      final order = List<int>.generate(levels.length, (i) => i)
        ..sort((x, y) => levels[y].compareTo(levels[x]));
      for (final i in order) {
        final score = levels[i] / floor;
        if (score < 4) break;
        final k = keys[i];
        final tick = k + fit.phaseAt(k.toDouble());
        if (!_looksLikeMinuteTone(env, tm, tick)) continue;
        if (!_missingTicksOk(fit, tm, k)) continue;
        found.add((score, k, isHour));
      }
    }
    if (found.isEmpty) return const [];
    found.sort((x, y) => y.$1.compareTo(x.$1));
    final best = found.first.$2;
    return [
      for (final f in found)
        if ((f.$2 - best) % 60 == 0) (f.$2, f.$3),
    ];
  }

  /// The 60 time code symbols ('0', '1', 'P', or null if unreadable) for the
  /// minute heard starting at relative phone second [k0], or null if the
  /// recording doesn't hold the whole minute.
  List<String?>? _bcdSymbols(
    TickFit fit,
    ({double a, double b, double residualMs}) tm,
    int k0,
  ) {
    final out = List<String?>.filled(60, null);
    for (var s = 0; s < 60; s++) {
      final k = k0 + s;
      final tick = k + fit.phaseAt(k.toDouble());
      final hi = _meanLow(_bcd, tm, tick + 0.05, tick + 0.17);
      final lo = _meanLow(_bcd, tm, tick + 0.86, tick + 0.96);
      final b1 = _meanLow(_bcd, tm, tick + 0.26, tick + 0.44);
      final b2 = _meanLow(_bcd, tm, tick + 0.56, tick + 0.74);
      if (hi == null || lo == null || b1 == null || b2 == null) return null;
      if (hi <= lo * 1.4) continue; // no clear pulse this second
      final mid = (hi + lo) / 2;
      out[s] = (b1 > mid && b2 > mid) ? 'P' : (b1 > mid ? '1' : '0');
    }
    return out;
  }

  /// The position markers clearly sit somewhere else than this minute tone
  /// puts them: the tone was picked at the wrong second.
  static bool _markersMisplaced(List<String?> sym) {
    int at(int shift) =>
        kMarkerSeconds.where((m) => sym[(m + shift) % 60] == 'P').length;
    if (at(0) > 1) return false;
    for (var sh = -30; sh < 30; sh++) {
      if (sh != 0 && at(sh) >= 4) return true;
    }
    return false;
  }

  static WwvBcd? _decodeBcd(List<String?> sym) {
    if (kMarkerSeconds.where((m) => sym[m] == 'P').length < 5) return null;
    final v = <String, int>{};
    for (final e in kBcdFields.entries) {
      var total = 0;
      for (final (sec, weight) in e.value) {
        final s = sym[sec];
        if (s == null || s == 'P') return null;
        if (s == '1') total += weight;
      }
      v[e.key] = total;
    }
    final year = 2000 + v['yearTens']! + v['yearUnits']!;
    if (v['minutes']! > 59 ||
        v['hours']! > 23 ||
        v['day']! < 1 ||
        v['day']! > 366) {
      return null;
    }
    if (v['yearUnits']! > 9 || v['yearTens']! > 90) return null;
    return WwvBcd(
      year: year,
      dayOfYear: v['day']!,
      hour: v['hours']!,
      minute: v['minutes']!,
    );
  }

  // ---------------------------------------------------------------- results

  /// Live view of the WWV tick: the tick envelope folded over one second,
  /// in 1 ms bins (normalised to 0..1), for a display. Empty until 3 s heard.
  List<double> liveFold({WwvStation station = WwvStation.wwv}) {
    final tm = _timing();
    final (first, last) = _fullSeconds(tm);
    if (last - first + 1 < 3) return const [];
    final fold = _fold(
      _tick[station]!,
      tm,
      first,
      last,
      _loudSeconds(_tone[station]!, tm, first, last),
    );
    var lo = fold[0], hi = fold[0];
    for (final v in fold) {
      lo = math.min(lo, v);
      hi = math.max(hi, v);
    }
    final span = hi - lo;
    return [for (final v in fold) span > 0 ? (v - lo) / span : 0.0];
  }

  /// Quick tick strength of everything heard so far, for choosing a band.
  double quickSnr({WwvStation station = WwvStation.wwv}) {
    final tm = _timing();
    final (first, last) = _fullSeconds(tm);
    if (last - first + 1 < 3) return 0;
    final fold = _fold(_tick[station]!, tm, first, last, const <int>{});
    final off = _fold(_click, tm, first, last, const <int>{});
    return _clickRatio(fold, off) > kMaxClickRatio ? 0 : _peak(fold).$2;
  }

  /// Works out the phone clock error from everything heard so far.
  ///
  /// [grid] is the listener's Maidenhead square (for the path delay; blank
  /// for none) and [extraDelayS] the radio + sound card delay (calibration).
  WwvResult analyse({
    String grid = '',
    double extraDelayS = 0,
    bool useBcd = true,
  }) {
    final res = WwvResult()..secondsHeard = secondsHeard;
    if (_n < (_chunkSeconds + 2) * fs) {
      res.reason = 'need at least ${_chunkSeconds + 2} s of audio';
      return res;
    }
    final tm = _timing();
    res.wwv = _fitTicks(WwvStation.wwv, tm);
    res.wwvh = _fitTicks(WwvStation.wwvh, tm);
    // Prefer WWV. Each station's ticks leak into the other's detector at
    // about a tenth of their strength, so WWV only counts as heard if its
    // ticks are at least a quarter as strong as WWVH's.
    final wwv = res.wwv!, wwvh = res.wwvh!;
    final useWwv = wwv.ok ? (!wwvh.ok || wwv.snr * 4 >= wwvh.snr) : !wwvh.ok;
    final fit = useWwv ? wwv : wwvh;
    res.station = fit.station;
    res.snr = fit.snr;
    final silent = levelDbfs < kSilentDbfs;
    if (!fit.ok || silent) {
      res.reason = silent
          ? 'almost no audio (${levelDbfs.toStringAsFixed(0)} dBFS): check the '
                'audio cable and the radio\'s volume'
          : fit.snr >= kMinTickSnr && fit.clicks
          ? 'that spike is a click, not a WWV tick (a sound card picking up '
                'interference?)'
          : fit.snr < kMinTickSnr
          ? 'ticks too weak (strength ${fit.snr.toStringAsFixed(1)}, need ${kMinTickSnr.toStringAsFixed(0)})'
          : 'ticks unsteady (${fit.spreadMs.toStringAsFixed(1)} ms spread)';
      return res;
    }
    res.spreadMs = fit.spreadMs;
    final path = grid.trim().isEmpty
        ? 0.0
        : pathDelaySeconds(grid, fit.station);
    res.pathDelayS = path;
    final lag = path + extraDelayS;

    // The tick heard in phone second k arrived at phone time k + phase(k).
    // It left the station on a whole UTC second S and took `lag` to arrive,
    // so the phone read (S + lag + error) then: error = k + phase(k) - lag - S.
    final tEnd = tm.a + tm.b * (_n - 1);
    final phaseEnd = fit.phaseAt(tEnd);
    res.fractionErrorS = _wrap(phaseEnd - lag, 1);
    res.clockErrorS = res.fractionErrorS;
    res.check = WwvCheck.fraction;

    var minutes = _findMinutes(fit, tm);
    // Read the time code after each minute heard. Markers in the wrong place
    // mean the tone was taken at the wrong second, so that minute is not
    // trusted at all.
    final frames = <(int, WwvBcd)>[];
    if (useBcd && minutes.isNotEmpty) {
      final suspect = <int>{};
      for (final k in ([for (final m in minutes) m.$1]..sort())) {
        final sym = _bcdSymbols(fit, tm, k);
        if (sym == null) continue; // the whole minute isn't in yet
        if (_markersMisplaced(sym)) {
          suspect.add(k);
          continue;
        }
        final code = _decodeBcd(sym);
        if (code != null) frames.add((k, code));
      }
      if (suspect.isNotEmpty) {
        res.minuteSuspect = true;
        minutes = [
          for (final m in minutes)
            if (!suspect.contains(m.$1)) m,
        ];
      }
    }
    if (minutes.isNotEmpty) {
      res.minuteFound = true;
      res.hourTone = minutes.any((m) => m.$2);
      final originS = _originUs! ~/ 1000000;

      // The error implied by second :00 heard at phone second k. The minute
      // tone alone pins it to the nearest whole minute; a time code frame
      // read there names the minute. Both carry the drift between that
      // minute and the end of the recording.
      double fromTone(int k) {
        final phase0 = fit.phaseAt(k.toDouble());
        final mod = ((originS % 60) + k) % 60;
        return _wrap(mod + phase0 - lag, 60) + (phaseEnd - phase0);
      }

      double fromCode(int k, WwvBcd code) {
        final phase0 = fit.phaseAt(k.toDouble());
        final trueMinute = code.utc.millisecondsSinceEpoch ~/ 1000;
        return (originS - trueMinute + k) + phase0 - lag + (phaseEnd - phase0);
      }

      res.clockErrorS = fromTone(minutes.first.$1);
      res.check = WwvCheck.seconds;
      // Trust a frame when it agrees with the minute tone (the clock is
      // within 30 s) or when a second frame agrees with it.
      final implied = [for (final (k, c) in frames) (c, fromCode(k, c))];
      (WwvBcd, double)? agreeing;
      for (final f in implied) {
        if ((f.$2 - res.clockErrorS).abs() < 0.5) {
          agreeing = f;
          break;
        }
      }
      if (agreeing == null) {
        for (var i = 0; i < implied.length && agreeing == null; i++) {
          for (var j = 0; j < implied.length; j++) {
            if (i != j && (implied[i].$2 - implied[j].$2).abs() < 0.5) {
              agreeing = implied[i];
              break;
            }
          }
        }
      }
      if (agreeing != null) {
        res.bcd = agreeing.$1;
        res.clockErrorS = agreeing.$2;
        res.check = WwvCheck.date;
      } else if (implied.isNotEmpty) {
        res.bcdUnconfirmed = true;
      }
    }
    res.ok = true;
    return res;
  }
}
