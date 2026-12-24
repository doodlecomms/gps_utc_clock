// SPDX-License-Identifier: MIT
// Part of GPS UTC Clock + WWV Decoder: https://github.com/doodlecomms/gps_utc_clock
/// One WWV time sync: picks the audio input, tunes the radio (by hand, or
/// through Hamlib CAT), listens, decodes, and decides whether the result is
/// trustworthy enough to correct the displayed clock.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../audio/audio_input.dart';
import '../rig/rig_control.dart';
import '../settings_service.dart';
import 'wwv_decoder.dart';
import 'wwv_signal.dart';

enum WwvPhase { idle, tuning, scanning, listening, done, failed }

/// A finished WWV measurement.
@immutable
class WwvSyncInfo {
  const WwvSyncInfo({
    required this.performedAt,
    required this.errorS,
    required this.check,
    required this.snr,
    required this.spreadMs,
    required this.station,
    required this.freqHz,
    required this.bcd,
    required this.practice,
    required this.practiceTrueErrorS,
    required this.pathDelayS,
    required this.delayMs,
    required this.secondsHeard,
    required this.applied,
    required this.note,
  });

  /// Device wall-clock time the sync finished (for "x min ago").
  final DateTime performedAt;

  /// Phone clock minus true UTC, seconds (+ = phone fast).
  final double errorS;
  final WwvCheck check;
  final double snr;
  final double spreadMs;
  final WwvStation station;
  final int freqHz;
  final WwvBcd? bcd;
  final bool practice;
  final double? practiceTrueErrorS;
  final double pathDelayS;
  final double delayMs;
  final double secondsHeard;

  /// Whether this result corrects the clock.
  final bool applied;

  /// Why it wasn't applied, or a remark.
  final String note;

  /// The correction to add to the phone clock: true UTC - phone.
  Duration get offset => Duration(microseconds: (-errorS * 1e6).round());

  WwvSyncInfo copyWith({bool? applied, String? note}) => WwvSyncInfo(
    performedAt: performedAt,
    errorS: errorS,
    check: check,
    snr: snr,
    spreadMs: spreadMs,
    station: station,
    freqHz: freqHz,
    bcd: bcd,
    practice: practice,
    practiceTrueErrorS: practiceTrueErrorS,
    pathDelayS: pathDelayS,
    delayMs: delayMs,
    secondsHeard: secondsHeard,
    applied: applied ?? this.applied,
    note: note ?? this.note,
  );

  String get checkText => switch (check) {
    WwvCheck.date => 'time code read (minute, hour, date checked)',
    WwvCheck.seconds => 'minute tone heard (whole seconds checked)',
    WwvCheck.fraction => 'fraction of a second only',
  };
}

class WwvController extends ChangeNotifier {
  WwvController(this.settings, this.rig);

  final SettingsService settings;
  final RigControl rig;

  static const Duration analyseEvery = Duration(seconds: 2);
  static const double maxListenS = 135;

  /// A clock more than [secondsOnlyMaxS] out needs the time code, and one
  /// frame that disagrees with the minute tone needs a second to confirm
  /// it: keep listening this long for it.
  static const double maxListenConfirmS = 195;

  /// No audio for this long: the input stopped.
  static const double noAudioS = 10;

  /// Ticks wandering more than this between 10 s chunks get a note.
  static const double steadySpreadMs = 2.0;

  /// A result changing the clock correction by more than this gets a note.
  static const double largeChangeS = 3.0;
  static const double scanDwellS = 10;
  static const double goodScanSnr = 20;

  /// Whole seconds from the minute tone alone are only trusted this far:
  /// beyond, the clock could be a whole minute out, so wait for the time code.
  static const double secondsOnlyMaxS = 2.0;

  WwvPhase phase = WwvPhase.idle;
  String status = '';
  String? error;
  bool practice = false;
  double? practiceError;
  DateTime? _listenStart;
  double levelDbfs = -120;
  double tickSnr = 0;
  List<double> fold = const [];
  WwvResult? live;
  int freqHz = 0;
  String modeName = '';
  String audioLabel = '';
  final List<(int, double)> scan = [];

  /// What the radio was last seen doing ("Radio on 10.0000 MHz USB",
  /// "Radio put back to 3.5780 MHz USB").
  String radioNote = '';

  /// The result that currently corrects the clock (not practice).
  WwvSyncInfo? lastSync;

  /// The last finished attempt, applied or not (practice included).
  WwvSyncInfo? lastResult;

  bool get busy =>
      phase == WwvPhase.tuning ||
      phase == WwvPhase.scanning ||
      phase == WwvPhase.listening;
  double get listenedS => _listenStart == null
      ? 0
      : DateTime.now().difference(_listenStart!).inMilliseconds / 1000;
  Duration get offset => lastSync?.offset ?? Duration.zero;
  bool get isSynced => lastSync != null;
  Duration? get timeSinceSync => lastSync == null
      ? null
      : DateTime.now().difference(lastSync!.performedAt);

  WwvAudioSource? _src;
  StreamSubscription<AudioChunk>? _sub;
  WwvDecoder? _dec;
  _SessionRecorder? _rec;
  Timer? _pttTimer;
  bool _cancel = false;
  bool _useNow = false;
  String? _cancelReason;
  DateTime _lastAudio = DateTime.now();

  // radio state from before we touched it
  double? _savedFreq;
  (int, int)? _savedMode;

  void resetToSystemClock() {
    lastSync = null;
    notifyListeners();
  }

  /// Use a result that wasn't applied automatically ("Use anyway").
  void applyResult(WwvSyncInfo info) {
    if (info.practice) return;
    lastSync = info.copyWith(applied: true, note: 'applied by hand');
    lastResult = lastSync;
    notifyListeners();
  }

  // ------------------------------------------------------------------ radio

  Future<void> _ensureRig() async {
    if (rig.connected) return;
    status = 'Connecting to the radio…';
    notifyListeners();
    UsbSerialDevice? dev;
    if (settings.rigModel != kRigModelDummy) {
      final devices = await rig.usbDevices();
      if (devices.isEmpty) {
        throw RigException(
          'No USB serial (CAT) cable found. Plug in the radio, or switch to Manual tuning.',
        );
      }
      dev = devices.firstWhere(
        (d) => d.key == settings.rigUsbKey,
        orElse: () => devices.first,
      );
      if (!dev.hasPermission && !await rig.requestUsbPermission(dev.deviceId)) {
        throw RigException('USB permission for ${dev.name} was not given');
      }
      if (dev.key != settings.rigUsbKey) {
        await settings.updateWwv(rigUsbKey: dev.key);
      }
    }
    await rig.connect(
      model: settings.rigModel,
      device: dev,
      baud: settings.rigBaud,
    );
  }

  Future<void> _saveRadio() async {
    if (_savedFreq != null) return; // already saved (e.g. by listening first)
    try {
      _savedFreq = await rig.getFreq();
    } on RigException {
      _savedFreq = null;
    }
    try {
      _savedMode = await rig.getMode();
    } on RigException {
      _savedMode = null;
    }
  }

  /// Puts the radio back where it was before WWV listening began.
  Future<void> restoreRadio() async {
    final f = _savedFreq, m = _savedMode;
    _savedFreq = null;
    _savedMode = null;
    if (!rig.connected || f == null) return;
    try {
      if (m != null && rig.canSetMode) await rig.setMode(m.$1, width: m.$2);
      await rig.setFreq(f);
      radioNote =
          'Radio put back to ${(f / 1e6).toStringAsFixed(4)} MHz'
          '${m != null ? ' ${RigMode.name(m.$1)}' : ''}';
    } on RigException catch (e) {
      error ??= 'Could not put the radio back: ${e.message}';
    }
    notifyListeners();
  }

  /// Tunes to [hz] and checks the radio really went there: some radios
  /// (ones that tune only the ham bands) quietly ignore a frequency they can't receive.
  Future<void> _tune(int hz) async {
    final ranges = await rig.rxRanges(rig.connectedModel);
    if (!RigControl.covers(ranges, hz)) {
      throw RigException(
        '${_radioName()} can\'t receive ${formatMHz(hz)} '
        '(it covers ${_rangesText(ranges)}).',
      );
    }
    await rig.setFreq(hz.toDouble());
    await Future<void>.delayed(const Duration(milliseconds: 150));
    double? got;
    try {
      got = await rig.getFreq();
    } on RigException {
      got = null; // can't read back: trust it
    }
    if (got != null && (got - hz).abs() > 1000) {
      radioNote = 'Radio on ${(got / 1e6).toStringAsFixed(4)} MHz';
      throw RigException(
        '${_radioName()} didn\'t go to ${formatMHz(hz)}: it reports '
        '${(got / 1e6).toStringAsFixed(4)} MHz. It probably can\'t receive there.',
      );
    }
    var mode = rig.wwvMode();
    if (rig.canSetMode) {
      try {
        await rig.setMode(mode);
      } on RigException {
        // the radio refused AM: USB on the carrier hears the ticks just as well
        if (mode != RigMode.usb) {
          mode = RigMode.usb;
          try {
            await rig.setMode(mode);
          } on RigException {
            mode = 0; // left as it was
          }
        }
      }
    }
    freqHz = hz;
    modeName = mode == 0 ? '' : RigMode.name(mode);
    radioNote =
        'Radio on ${((got ?? hz) / 1e6).toStringAsFixed(4)} MHz'
        '${modeName.isEmpty ? '' : ' $modeName'}';
  }

  String _radioName() {
    final n = rig.connectedLabel.split(' · ').first;
    return n.isEmpty ? 'The radio' : 'The $n';
  }

  static String _rangesText(List<(double, double)> r) => r
      .map(
        (x) =>
            '${(x.$1 / 1e6).toStringAsFixed(1)}–${(x.$2 / 1e6).toStringAsFixed(1)} MHz',
      )
      .join(', ');

  /// A frequency button: tune there now and just listen (Hamlib only). The
  /// radio's own setting is saved first and put back after.
  Future<void> listenOn(int hz) async {
    if (!settings.wwvTuneHamlib) {
      await settings.updateWwv(freqHz: hz);
      freqHz = hz;
      notifyListeners();
      return;
    }
    try {
      await _ensureRig();
      await _saveRadio();
      await _tune(hz);
      error = null;
      // only marked as picked once the radio is really there
      await settings.updateWwv(freqHz: hz);
    } on RigException catch (e) {
      error = e.message;
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- audio

  Future<WwvAudioSource> _source() async {
    final pick = settings.audioInput;
    if (pick == 'practice') {
      var path = 0.0;
      try {
        if (settings.grid.trim().isNotEmpty) {
          path = pathDelaySeconds(settings.grid, WwvStation.wwv);
        }
      } catch (_) {}
      return PracticeAudioSource(
        pathDelayS: path,
        extraDelayS: settings.wwvDelayMs / 1000,
      );
    }
    if (!await AudioInput.requestPermission()) {
      throw RigException('Audio input permission is needed to hear WWV');
    }
    final devices = await AudioInput.devices();
    AudioDevice? dev;
    if (pick.isNotEmpty) {
      for (final d in devices) {
        if ('${d.typeName}:${d.name}' == pick) dev = d;
      }
    }
    // no saved choice: a USB audio input (the radio) if one is plugged in
    dev ??= devices.where((d) => d.usb).firstOrNull;
    return DeviceAudioSource(device: dev);
  }

  void _resetDecoder(int fs) {
    _dec = WwvDecoder(sampleRate: fs);
    if (kDebugMode) _rec = _SessionRecorder(fs);
    _listenStart = DateTime.now();
    live = null;
    fold = const [];
    tickSnr = 0;
  }

  // ------------------------------------------------------------------ sync

  Future<void> start() async {
    if (busy) return;
    _cancel = false;
    _useNow = false;
    _cancelReason = null;
    error = null;
    scan.clear();
    radioNote = '';
    live = null;
    fold = const [];
    tickSnr = 0;
    levelDbfs = -120;
    phase = WwvPhase.tuning;
    status = 'Starting…';
    notifyListeners();
    try {
      final src = await _source();
      _src = src;
      practice = src is PracticeAudioSource;
      practiceError = practice
          ? (src as PracticeAudioSource).clockErrorS
          : null;
      final useRig = !practice && settings.wwvTuneHamlib;
      if (useRig) {
        await _ensureRig();
        await _saveRadio();
        _startPttWatch();
      }
      final (fs, stream) = await src.start();
      audioLabel = src.label;
      _resetDecoder(fs);
      _lastAudio = DateTime.now();
      _sub = stream.listen((c) {
        _lastAudio = DateTime.now();
        _dec?.add(c.samples, c.wallUs);
        if (kDebugMode) _rec?.add(c);
        levelDbfs = _dec?.levelDbfs ?? -120;
      }, onError: (Object e) => _stopWith('Audio stopped: $e'));

      if (useRig) {
        var hz = settings.wwvFreqHz;
        if (hz == 0) {
          hz = await _scan(fs);
        } else if (hz != freqHz || modeName.isEmpty) {
          await _tune(hz);
        }
        if (_cancel) throw _Cancelled();
        _resetDecoder(fs); // start fresh on the chosen band
      } else {
        freqHz = practice ? 10000000 : settings.wwvFreqHz;
        modeName = practice ? 'simulated' : '';
      }

      phase = WwvPhase.listening;
      notifyListeners();
      final r = await _listen();
      _finish(r);
    } on _Cancelled {
      phase = WwvPhase.failed;
      error = _cancelReason ?? 'Stopped';
    } on RigException catch (e) {
      phase = WwvPhase.failed;
      error = e.message;
    } catch (e) {
      phase = WwvPhase.failed;
      error = e.toString();
    } finally {
      _pttTimer?.cancel();
      _pttTimer = null;
      await _sub?.cancel();
      _sub = null;
      await _src?.stop();
      _src = null;
      if (kDebugMode) await _rec?.save();
      if (settings.wwvTuneHamlib && !practice) {
        if (settings.wwvRestoreRadio) {
          await restoreRadio();
        } else {
          _savedFreq = null;
          _savedMode = null;
        }
      }
      status = phase == WwvPhase.done ? 'Done' : (error ?? '');
      notifyListeners();
    }
  }

  void stop() => _stopWith('Stopped');

  /// The minute tone is in: a result can be used without waiting for the
  /// time code.
  bool get canUseNow =>
      phase == WwvPhase.listening && (live?.ok ?? false) && live!.minuteFound;

  /// Stop listening and use what has been measured so far.
  void useNow() {
    if (canUseNow) _useNow = true;
  }

  void _stopWith(String reason) {
    if (!busy) return;
    _cancel = true;
    _cancelReason ??= reason;
  }

  /// Asks the radio every 1.5-3 s (at random) whether it is transmitting.
  /// Random, because on a combined interface (DigiRig and the like) each
  /// serial query can put a faint click in the audio: at a fixed once a
  /// second those clicks pile up in the fold and look just like a tick.
  void _startPttWatch() {
    if (!rig.canGetPtt) return;
    final rnd = math.Random();
    void next() {
      _pttTimer = Timer(
        Duration(milliseconds: 1500 + rnd.nextInt(1500)),
        () async {
          if (await rig.getPtt() == true) {
            _stopWith(
              'The radio started transmitting: sync stopped and the radio put back',
            );
          }
          if (_pttTimer != null) next();
        },
      );
    }

    next();
  }

  Future<void> _sleep(double seconds) async {
    final end = DateTime.now().add(
      Duration(milliseconds: (seconds * 1000).round()),
    );
    while (DateTime.now().isBefore(end)) {
      if (_cancel) throw _Cancelled();
      if (_useNow) return;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (DateTime.now().difference(_lastAudio).inMilliseconds >
          noAudioS * 1000) {
        _stopWith(
          'No audio has arrived for ${noAudioS.round()} s: the audio input '
          'stopped (cable unplugged?)',
        );
      }
      notifyListeners(); // keeps the level meter and timer moving
    }
  }

  /// Tries the WWV bands, best first for the time of day, ~10 s each; stops
  /// at the first with clear ticks, else takes the best.
  Future<int> _scan(int fs) async {
    phase = WwvPhase.scanning;
    (int, double)? best;
    final ranges = await rig.rxRanges(rig.connectedModel);
    final bands = wwvFrequenciesBestFirst(
      DateTime.now().toUtc(),
    ).where((hz) => RigControl.covers(ranges, hz)).toList();
    if (bands.isEmpty) {
      throw RigException(
        '${_radioName()} can\'t receive any WWV frequency '
        '(it covers ${_rangesText(ranges)}).',
      );
    }
    for (final hz in bands) {
      status = 'Trying ${formatMHz(hz)}…';
      try {
        await _tune(hz);
      } on RigException {
        scan.add((hz, -1)); // the radio wouldn't go there
        continue;
      }
      _resetDecoder(fs);
      notifyListeners();
      await _sleep(scanDwellS);
      final snr = math.max(
        _dec!.quickSnr(),
        _dec!.quickSnr(station: WwvStation.wwvh),
      );
      scan.add((hz, snr));
      if (best == null || snr > best.$2) best = (hz, snr);
      if (snr >= goodScanSnr) break;
    }
    if (best == null) {
      throw RigException(
        '${_radioName()} wouldn\'t tune to any WWV frequency. ${error ?? ''}',
      );
    }
    final pick = best.$1;
    if (pick != freqHz) await _tune(pick);
    return pick;
  }

  Future<WwvResult> _listen() async {
    WwvResult? r;
    while (true) {
      await _sleep(analyseEvery.inMilliseconds / 1000);
      final dec = _dec!;
      r = dec.analyse(
        grid: settings.grid,
        extraDelayS: settings.wwvDelayMs / 1000,
      );
      live = r;
      final station = r.ok ? r.station : WwvStation.wwv;
      // clicks aren't ticks: they don't count towards the meter
      double real(TickFit? f) => f == null || f.clicks ? 0 : f.snr;
      tickSnr = r.wwv == null
          ? dec.quickSnr()
          : math.max(real(r.wwv), real(r.wwvh));
      fold = dec.liveFold(station: station);
      final t = listenedS;
      status = _liveStatus(r, t);
      notifyListeners();
      if (_useNow && r.ok && r.minuteFound) break;
      _useNow = false;
      if (_goodEnough(r, t)) break;
      if (t >= _listenLimit(r) || dec.full) break;
      if (t >= 60 && tickSnr < 6) break; // nothing there: don't wait 2 minutes
    }
    return r;
  }

  String _liveStatus(WwvResult r, double t) {
    final secs = '${t.round()} s';
    if (!r.ok) return 'Listening $secs — ${r.reason}';
    if (!r.minuteFound) {
      return 'Listening $secs — ticks found, waiting for the minute tone';
    }
    if (r.check == WwvCheck.seconds && r.clockErrorS.abs() > secondsOnlyMaxS) {
      return r.bcdUnconfirmed
          ? 'Listening $secs — big error and the time code didn\'t match: '
                'waiting for another minute to confirm'
          : 'Listening $secs — big error: reading the time code to be sure';
    }
    if (r.check == WwvCheck.seconds) {
      return 'Listening $secs — minute tone heard, settling';
    }
    return 'Listening $secs — time code read';
  }

  /// A clock far out whose time code frame wasn't confirmed waits for a
  /// second frame; everything else stops at [maxListenS].
  double _listenLimit(WwvResult r) =>
      r.ok &&
          r.check == WwvCheck.seconds &&
          r.clockErrorS.abs() > secondsOnlyMaxS
      ? maxListenConfirmS
      : maxListenS;

  bool _goodEnough(WwvResult r, double t) {
    if (t < 25 || !r.ok || !r.minuteFound) return false;
    final fit = r.station == WwvStation.wwv ? r.wwv! : r.wwvh!;
    if (fit.chunksUsed < 3 || fit.spreadMs > 2.0) return false;
    // The target is the right time to well under 2 s. The ticks give the
    // fraction to about a millisecond and the minute tone the whole seconds,
    // so a small error needs nothing more; anything bigger waits for the time
    // code to confirm the minute, hour and date.
    if (r.check == WwvCheck.date) return true;
    return r.check == WwvCheck.seconds &&
        r.clockErrorS.abs() <= secondsOnlyMaxS;
  }

  void _finish(WwvResult r) {
    if (!r.ok) {
      phase = WwvPhase.failed;
      error = 'No result: ${r.reason}';
      return;
    }
    var apply = !practice;
    final notes = <String>[];
    if (r.check == WwvCheck.fraction) {
      apply = false;
      notes.add(
        'The minute tone wasn\'t heard, so only the fraction of a second is known.',
      );
    } else if (r.check == WwvCheck.seconds &&
        r.clockErrorS.abs() > secondsOnlyMaxS) {
      apply = false;
      notes.add(
        '${r.bcdUnconfirmed ? 'The time code was read but didn\'t match the minute tone, and no second minute confirmed it' : 'The time code wasn\'t read'}: '
        'the minute tone alone can\'t tell a clock '
        '${r.clockErrorS.abs().round()} s off from one a whole minute further. '
        'Use it only if you know the clock is within 30 s.',
      );
    } else if (r.bcdUnconfirmed) {
      notes.add(
        'A time code frame was misread (it named another minute), so only '
        'the minute tone was used.',
      );
    }
    if (!(r.spreadMs <= steadySpreadMs)) {
      notes.add(
        'The ticks were unsteady (±${r.spreadMs.toStringAsFixed(1)} ms): a '
        'fading or noisy signal. Measuring again may give a better result.',
      );
    }
    if (settings.grid.trim().isEmpty) {
      notes.add(
        'No grid square set: the signal\'s travel time (a few ms to ~25 ms) '
        'isn\'t allowed for.',
      );
    }
    final prev = lastSync;
    if (apply &&
        prev != null &&
        (prev.errorS - r.clockErrorS).abs() > largeChangeS) {
      notes.add(
        'This changes the correction by '
        '${(prev.errorS - r.clockErrorS).abs().toStringAsFixed(1)} s from the '
        'last WWV result.',
      );
    }
    var note = notes.join('\n');
    if (practice) note = 'Practice: the clock correction is not changed.';
    final info = WwvSyncInfo(
      performedAt: DateTime.now(),
      errorS: r.clockErrorS,
      check: r.check,
      snr: r.snr,
      spreadMs: r.spreadMs,
      station: r.station,
      freqHz: freqHz,
      bcd: r.bcd,
      practice: practice,
      practiceTrueErrorS: practiceError,
      pathDelayS: r.pathDelayS,
      delayMs: settings.wwvDelayMs,
      secondsHeard: r.secondsHeard,
      applied: apply,
      note: note,
    );
    lastResult = info;
    if (apply) lastSync = info;
    phase = WwvPhase.done;
  }

  /// Calibrate the radio + sound card delay against a GPS measurement taken
  /// while nothing changed the phone clock: whatever WWV still disagrees by
  /// is delay the decoder didn't know about. Returns the new delay (ms).
  Future<double?> calibrateAgainst(double gpsErrorS) async {
    final r = lastResult;
    if (r == null || r.practice || r.check == WwvCheck.fraction) return null;
    final residualMs = (r.errorS - gpsErrorS) * 1000;
    final newDelay = (r.delayMs + residualMs).clamp(-50.0, 500.0);
    await settings.updateWwv(delayMs: (newDelay * 10).roundToDouble() / 10);
    return settings.wwvDelayMs;
  }

  @override
  void dispose() {
    _cancel = true;
    _pttTimer?.cancel();
    _pttTimer = null;
    _sub?.cancel();
    _src?.stop();
    super.dispose();
  }
}

class _Cancelled implements Exception {}

/// Debug builds only: keeps the session's audio and buffer timestamps and
/// writes them to the app's files dir (wwv-last.wav + wwv-last.csv), so a
/// session can be pulled with `adb exec-out run-as <app id> cat files/...`
/// and replayed through the decoder (test/wwv_real_recording_test.dart).
class _SessionRecorder {
  _SessionRecorder(this.fs);
  final int fs;
  final List<AudioChunk> chunks = [];
  int _n = 0;

  void add(AudioChunk c) {
    if (_n > fs * 300) return;
    chunks.add(c);
    _n += c.samples.length;
  }

  Future<void> save() async {
    if (chunks.isEmpty) return;
    try {
      final dir = await AudioInput.filesDir();
      if (dir == null) return;
      final data = ByteData(44 + _n * 2);
      void tag(int o, String t) {
        for (var i = 0; i < 4; i++) {
          data.setUint8(o + i, t.codeUnitAt(i));
        }
      }

      tag(0, 'RIFF');
      data.setUint32(4, 36 + _n * 2, Endian.little);
      tag(8, 'WAVE');
      tag(12, 'fmt ');
      data.setUint32(16, 16, Endian.little);
      data.setUint16(20, 1, Endian.little);
      data.setUint16(22, 1, Endian.little);
      data.setUint32(24, fs, Endian.little);
      data.setUint32(28, fs * 2, Endian.little);
      data.setUint16(32, 2, Endian.little);
      data.setUint16(34, 16, Endian.little);
      tag(36, 'data');
      data.setUint32(40, _n * 2, Endian.little);
      final csv = StringBuffer('first_sample,samples,wall_us,hw\n');
      var k = 0;
      for (final c in chunks) {
        csv.writeln(
          '$k,${c.samples.length},${c.wallUs},${c.hwTimestamp ? 1 : 0}',
        );
        for (final v in c.samples) {
          data.setInt16(
            44 + k * 2,
            (v.clamp(-1.0, 1.0) * 32767).round(),
            Endian.little,
          );
          k++;
        }
      }
      await File('$dir/wwv-last.wav').writeAsBytes(data.buffer.asUint8List());
      await File('$dir/wwv-last.csv').writeAsString(csv.toString());
    } catch (_) {
      // debugging aid only
    }
  }
}
