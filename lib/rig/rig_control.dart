/// Radio control through Hamlib (libhamlib.so, built from
/// https://github.com/doodlecomms/hamlib-android) over a USB serial (CAT)
/// cable. Every call goes to android/.../RigChannel.kt, which runs Hamlib on
/// its own thread.
library;

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Hamlib mode bits (rig.h RIG_MODE_*).
class RigMode {
  static const int am = 1;
  static const int cw = 2;
  static const int usb = 4;
  static const int lsb = 8;
  static const int fm = 32;
  static const int pktUsb = 2048;
  static const int sam = 65536;

  static String name(int mode) => switch (mode) {
    am => 'AM',
    cw => 'CW',
    usb => 'USB',
    lsb => 'LSB',
    fm => 'FM',
    pktUsb => 'USB-D',
    sam => 'SAM',
    0 => '—',
    _ => 'mode $mode',
  };
}

/// Hamlib's dummy radio: works with no hardware (for trying the app).
const int kRigModelDummy = 1;

/// QRP Labs QMX (riglist.h RIG_MODEL_QRPLABS_QMX). No AM: WWV is received
/// in USB tuned to the carrier.
const int kRigModelQmx = 2057;

/// Radios that only tune inside the ham bands, whatever Hamlib says (Hamlib
/// gives the QMX a flat 4-14 MHz). No WWV frequency is inside a ham band, so
/// these can't receive WWV. Checked on a real QMX: 80 m stops at 3.5 and 4.0.
const Map<int, List<(double, double)>> kHamBandOnlyRadios = {
  kRigModelQmx: [
    (1.8e6, 2.0e6),
    (3.5e6, 4.0e6),
    (5.3e6, 5.41e6),
    (7.0e6, 7.3e6),
    (10.1e6, 10.15e6),
    (14.0e6, 14.35e6),
    (18.068e6, 18.168e6),
    (21.0e6, 21.45e6),
    (24.89e6, 24.99e6),
    (28.0e6, 29.7e6),
    (50.0e6, 54.0e6),
  ],
};

class RigModelEntry {
  const RigModelEntry(this.id, this.manufacturer, this.name);
  final int id;
  final String manufacturer;
  final String name;
  String get label => '$manufacturer $name';
}

class UsbSerialDevice {
  const UsbSerialDevice({
    required this.deviceId,
    required this.name,
    required this.vendorId,
    required this.productId,
    required this.ports,
    required this.driver,
    required this.hasPermission,
  });
  final int deviceId;
  final String name;
  final int vendorId;
  final int productId;
  final int ports;
  final String driver;
  final bool hasPermission;

  /// Stable across plugging in again (the device id isn't).
  String get key =>
      '${vendorId.toRadixString(16)}:${productId.toRadixString(16)}';
  String get label => '$name ($driver, $key)';
}

class RigException implements Exception {
  RigException(this.message);
  final String message;
  @override
  String toString() => message;
}

class RigControl extends ChangeNotifier {
  static const _ch = MethodChannel('gps_utc_clock/rig');

  bool get supported => !kIsWeb && Platform.isAndroid;

  bool? _loaded;
  String? loadError;
  String version = '';
  bool connected = false;
  String connectedLabel = '';
  int connectedModel = 0;

  /// Modes the connected radio can receive in (Hamlib mode bits).
  int rxModes = 0;
  bool canGetPtt = false;
  bool canSetMode = false;
  String? lastError;
  List<RigModelEntry>? _models;
  final Map<int, List<(double, double)>> _ranges = {};

  Future<T?> _call<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _ch.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw RigException(e.message ?? e.code);
    } on MissingPluginException {
      throw RigException('Rig control is not available on this device');
    }
  }

  /// Loads Hamlib once. False (see [loadError]) if this phone can't run it.
  Future<bool> load() async {
    if (_loaded != null) return _loaded!;
    if (!supported) {
      loadError = 'Rig control needs Android';
      return _loaded = false;
    }
    try {
      final r = await _call<Map>('load');
      _loaded = r?['ok'] == true;
      version = (r?['version'] as String?) ?? '';
      loadError = r?['error'] as String?;
    } on RigException catch (e) {
      _loaded = false;
      loadError = e.message;
    }
    notifyListeners();
    return _loaded!;
  }

  /// Every radio Hamlib can drive over a serial cable, plus the dummy radio,
  /// sorted by manufacturer and name.
  Future<List<RigModelEntry>> models() async {
    if (_models != null) return _models!;
    if (!await load()) return const [];
    final list = await _call<List>('models') ?? const [];
    return _models = [
      for (final m in list.cast<Map>())
        RigModelEntry(
          m['id'] as int,
          (m['mfg'] as String).trim(),
          (m['name'] as String).trim(),
        ),
    ];
  }

  /// Where [model] can receive, per Hamlib (empty if Hamlib doesn't say).
  Future<List<(double, double)>> rxRanges(int model) async {
    final cached = _ranges[model] ?? kHamBandOnlyRadios[model];
    if (cached != null) return cached;
    if (!await load()) return const [];
    final flat = (await _call<List>('rxRanges', {'model': model}) ?? const [])
        .cast<num>();
    return _ranges[model] = [
      for (var i = 0; i + 1 < flat.length; i += 2)
        (flat[i].toDouble(), flat[i + 1].toDouble()),
    ];
  }

  /// Whether [hz] is inside [ranges]; true when the ranges aren't known.
  static bool covers(List<(double, double)> ranges, int hz) =>
      ranges.isEmpty || ranges.any((r) => hz >= r.$1 && hz <= r.$2);

  Future<List<UsbSerialDevice>> usbDevices() async {
    if (!supported) return const [];
    final list = await _call<List>('usbDevices') ?? const [];
    return [
      for (final m in list.cast<Map>())
        UsbSerialDevice(
          deviceId: m['deviceId'] as int,
          name: (m['name'] as String?) ?? 'USB serial',
          vendorId: m['vendorId'] as int,
          productId: m['productId'] as int,
          ports: m['ports'] as int,
          driver: (m['driver'] as String?) ?? '',
          hasPermission: m['permission'] == true,
        ),
    ];
  }

  /// Asks Android for access to the USB device (shows the system prompt).
  Future<bool> requestUsbPermission(int deviceId) async =>
      await _call<bool>('requestUsbPermission', {'deviceId': deviceId}) ??
      false;

  /// Opens the radio. [baud] 0 = the model's fastest rate. The dummy model
  /// needs no USB device.
  Future<void> connect({
    required int model,
    UsbSerialDevice? device,
    int port = 0,
    int baud = 0,
  }) async {
    lastError = null;
    if (!await load()) {
      throw RigException(loadError ?? 'Hamlib could not be loaded');
    }
    try {
      final r = await _call<Map>('connect', {
        'model': model,
        'deviceId': device?.deviceId,
        'port': port,
        'baud': baud,
      });
      connected = true;
      connectedModel = model;
      rxModes = (r?['rxModes'] as int?) ?? 0;
      canGetPtt = r?['canGetPtt'] == true;
      canSetMode = r?['canSetMode'] == true;
      final name = (r?['name'] as String?) ?? 'model $model';
      connectedLabel = device == null ? name : '$name · ${device.name}';
    } on RigException catch (e) {
      connected = false;
      lastError = e.message;
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    try {
      await _call('disconnect');
    } catch (_) {}
    connected = false;
    connectedLabel = '';
    notifyListeners();
  }

  Future<double> getFreq() async => (await _call<double>('getFreq'))!;
  Future<void> setFreq(double hz) => _call('setFreq', {'hz': hz});

  Future<(int mode, int width)> getMode() async {
    final r = (await _call<List>('getMode'))!;
    return (r[0] as int, r[1] as int);
  }

  /// [width] -1 keeps the radio's current filter.
  Future<void> setMode(int mode, {int width = -1}) =>
      _call('setMode', {'mode': mode, 'width': width});

  /// true if the radio says it is transmitting, null if it can't tell.
  Future<bool?> getPtt() async {
    if (!canGetPtt) return null;
    try {
      return await _call<bool>('getPtt');
    } on RigException {
      return null;
    }
  }

  /// The mode WWV is best heard in on this radio: AM, else synchronous AM,
  /// else USB tuned to the carrier (the 1 kHz ticks come through at 1 kHz).
  int wwvMode() {
    if (rxModes & RigMode.am != 0) return RigMode.am;
    if (rxModes & RigMode.sam != 0) return RigMode.sam;
    return RigMode.usb;
  }
}
