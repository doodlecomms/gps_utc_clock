import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../wwv/wwv_sim.dart';

/// One buffer of mono audio with the phone wall-clock time of its first
/// sample.
class AudioChunk {
  const AudioChunk(this.samples, this.wallUs, {this.hwTimestamp = true});
  final Float32List samples;
  final int wallUs;

  /// False when the platform gave no capture timestamp and the time is an
  /// estimate (less accurate, but the line fit still helps).
  final bool hwTimestamp;
}

class AudioDevice {
  const AudioDevice({
    required this.id,
    required this.name,
    required this.typeName,
    required this.usb,
  });
  final int id;
  final String name;
  final String typeName;
  final bool usb;

  String get label =>
      name.isEmpty || name == typeName ? typeName : '$typeName · $name';
}

/// Where the decoder's audio comes from.
abstract class WwvAudioSource {
  String get label;

  /// Starts the audio; chunks arrive on the returned stream until [stop].
  Future<(int sampleRate, Stream<AudioChunk>)> start();
  Future<void> stop();
}

/// Platform channel to android/.../AudioCapture.kt.
class AudioInput {
  static const _method = MethodChannel('gps_utc_clock/audio');
  static const _events = EventChannel('gps_utc_clock/audio/pcm');

  static bool get supported => !kIsWeb && Platform.isAndroid;

  static Future<bool> requestPermission() async {
    if (!supported) return false;
    return await _method.invokeMethod<bool>('requestPermission') ?? false;
  }

  /// The app's private files directory (debug recordings go there).
  static Future<String?> filesDir() async {
    if (!supported) return null;
    return _method.invokeMethod<String>('filesDir');
  }

  static Future<List<AudioDevice>> devices() async {
    if (!supported) return const [];
    final list =
        await _method.invokeListMethod<Map>('inputDevices') ?? const [];
    return [
      for (final m in list)
        AudioDevice(
          id: m['id'] as int,
          name: (m['name'] as String?) ?? '',
          typeName: (m['typeName'] as String?) ?? 'Input',
          usb: m['usb'] == true,
        ),
    ];
  }
}

/// A real input: the radio's USB audio, or the microphone.
class DeviceAudioSource implements WwvAudioSource {
  DeviceAudioSource({this.device});

  /// null = the phone's default input.
  final AudioDevice? device;
  StreamSubscription<dynamic>? _sub;
  StreamController<AudioChunk>? _out;
  String _openedAs = '';

  @override
  String get label =>
      _openedAs.isNotEmpty ? _openedAs : (device?.label ?? 'Default input');

  @override
  Future<(int, Stream<AudioChunk>)> start() async {
    final out = StreamController<AudioChunk>();
    _out = out;
    // listen first, so no buffer is missed once capture starts
    _sub = AudioInput._events.receiveBroadcastStream().listen((e) {
      final m = e as Map;
      final pcm = m['pcm'] as Uint8List;
      final bd = ByteData.sublistView(pcm);
      final n = pcm.length ~/ 2;
      final x = Float32List(n);
      for (var i = 0; i < n; i++) {
        x[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
      }
      out.add(AudioChunk(x, m['wallUs'] as int, hwTimestamp: m['hw'] == true));
    }, onError: (Object err) => out.addError(err));
    try {
      final r = await AudioInput._method.invokeMapMethod<String, dynamic>(
        'start',
        {'deviceId': device?.id, 'sampleRate': 8000},
      );
      final routed = (r?['device'] as String?) ?? '';
      _openedAs = routed.isNotEmpty ? routed : label;
      return (r!['sampleRate'] as int, out.stream);
    } catch (e) {
      await stop();
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    try {
      await AudioInput._method.invokeMethod('stop');
    } catch (_) {}
    await _out?.close();
    _out = null;
  }
}

/// Practice: simulated WWV made on the fly, as if the phone clock were off
/// by [clockErrorS]. Needs no radio and is never applied to the clock.
class PracticeAudioSource implements WwvAudioSource {
  PracticeAudioSource({
    double? clockErrorS,
    this.noise = 0.35,
    this.pathDelayS = 0,
    this.extraDelayS = 0,
  }) : clockErrorS = clockErrorS ?? _randomError();

  /// A random error of a few tenths to a few seconds, either way.
  static double _randomError() {
    final r = math.Random();
    final v = 0.05 + r.nextDouble() * 2.4;
    return ((r.nextBool() ? v : -v) * 1000).roundToDouble() / 1000;
  }

  final double clockErrorS;
  final double noise;

  /// Travel time from WWV and the radio's own delay, so a practice run with
  /// a grid square set comes out the same as the real thing would.
  final double pathDelayS;
  final double extraDelayS;
  static const int rate = 8000;
  Timer? _timer;
  StreamController<AudioChunk>? _out;

  @override
  String get label => 'Practice (simulated WWV)';

  @override
  Future<(int, Stream<AudioChunk>)> start() async {
    final startUs = DateTime.now().microsecondsSinceEpoch;
    final sim = WwvSimulator(
      sampleRate: rate,
      startWallUs: startUs,
      clockErrorS: clockErrorS,
      pathDelayS: pathDelayS,
      extraDelayS: extraDelayS,
      noise: noise,
      fadeDepth: 0.4,
      seed: startUs,
    );
    final out = StreamController<AudioChunk>();
    _out = out;
    var made = 0;
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final due =
          ((DateTime.now().microsecondsSinceEpoch - startUs) * rate / 1e6)
              .floor();
      if (due <= made) return;
      out.add(
        AudioChunk(sim.generate(made, due - made), sim.wallUsOfSample(made)),
      );
      made = due;
    });
    return (rate, out.stream);
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _out?.close();
    _out = null;
  }
}
