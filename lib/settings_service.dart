import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persisted user settings: local-time display format and app theme.
///
/// Choices are stored with `shared_preferences` so they survive app restarts.
class SettingsService extends ChangeNotifier {
  static const _kLocalUse24h = 'local_time_use_24h';
  static const _kThemeMode = 'theme_mode';
  static const _kOverlayEnabled = 'overlay_enabled';

  bool _loaded = false;
  bool _localUse24h = false; // default: 12-hour on first launch
  ThemeMode _themeMode = ThemeMode.dark; // default: dark on first launch
  bool _overlayEnabled = false; // floating UTC chip over other apps (Android)

  /// Whether initial load from disk has completed.
  bool get loaded => _loaded;

  /// `true`  -> local time shown as 24-hour `HH:mm:ss`
  /// `false` -> local time shown as 12-hour `hh:mm:ss AM/PM`
  ///
  /// Never affects the UTC display, which is always 24-hour.
  bool get localUse24h => _localUse24h;

  /// System / light / dark. Applied to `MaterialApp.themeMode`.
  ThemeMode get themeMode => _themeMode;

  /// Whether the user wants the floating UTC chip shown over other apps.
  /// The actual overlay/permission state is owned by `UtcOverlayController`.
  bool get overlayEnabled => _overlayEnabled;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _localUse24h = prefs.getBool(_kLocalUse24h) ?? false;
    _themeMode = _parseThemeMode(prefs.getString(_kThemeMode));
    _overlayEnabled = prefs.getBool(_kOverlayEnabled) ?? false;
    await loadWwv();
    _loaded = true;
    notifyListeners();
  }

  Future<void> setLocalUse24h(bool value) async {
    if (_localUse24h == value) return;
    _localUse24h = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kLocalUse24h, value);
  }

  Future<void> setThemeMode(ThemeMode value) async {
    if (_themeMode == value) return;
    _themeMode = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kThemeMode, value.name);
  }

  Future<void> setOverlayEnabled(bool value) async {
    if (_overlayEnabled == value) return;
    _overlayEnabled = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kOverlayEnabled, value);
  }

  // ------------------------------------------------------------ WWV sync

  static const _kWwvTuneHamlib = 'wwv_tune_hamlib';
  static const _kRigModel = 'rig_model';
  static const _kRigBaud = 'rig_baud';
  static const _kRigUsbKey = 'rig_usb_key';
  static const _kAudioInput = 'wwv_audio_input';
  static const _kGrid = 'grid_square';
  static const _kWwvDelayMs = 'wwv_delay_ms';
  static const _kWwvFreq = 'wwv_freq_hz';
  static const _kWwvRestore = 'wwv_restore_radio';

  /// Tune the radio through Hamlib (CAT); false = the user tunes by hand.
  bool wwvTuneHamlib = false;

  /// Hamlib rig model (default Yaesu FT-857) and serial speed (0 = fastest).
  int rigModel = 1022;
  int rigBaud = 0;

  /// The USB serial adapter last used, as "vendor:product" (hex).
  String rigUsbKey = '';

  /// Audio input for WWV: '' = default, 'practice', or "type:name".
  String audioInput = '';

  /// Maidenhead grid square, for the path delay from WWV.
  String grid = '';

  /// Radio + sound card delay, from calibration (ms).
  double wwvDelayMs = 0;

  /// Last WWV frequency picked (0 = automatic).
  int wwvFreqHz = 0;

  /// Put the radio back on its own frequency and mode after a sync.
  bool wwvRestoreRadio = true;

  Future<void> loadWwv() async {
    final p = await SharedPreferences.getInstance();
    wwvTuneHamlib = p.getBool(_kWwvTuneHamlib) ?? false;
    rigModel = p.getInt(_kRigModel) ?? 1022;
    if (rigModel == 2057) rigModel = 1022; // QMX dropped: can't receive WWV
    rigBaud = p.getInt(_kRigBaud) ?? 0;
    rigUsbKey = p.getString(_kRigUsbKey) ?? '';
    audioInput = p.getString(_kAudioInput) ?? '';
    grid = p.getString(_kGrid) ?? '';
    wwvDelayMs = p.getDouble(_kWwvDelayMs) ?? 0;
    wwvFreqHz = p.getInt(_kWwvFreq) ?? 0;
    wwvRestoreRadio = p.getBool(_kWwvRestore) ?? true;
  }

  /// Changes any WWV setting and saves them all.
  Future<void> updateWwv({
    bool? tuneHamlib,
    int? rigModel,
    int? rigBaud,
    String? rigUsbKey,
    String? audioInput,
    String? grid,
    double? delayMs,
    int? freqHz,
    bool? restoreRadio,
  }) async {
    if (tuneHamlib != null) wwvTuneHamlib = tuneHamlib;
    if (rigModel != null) this.rigModel = rigModel;
    if (rigBaud != null) this.rigBaud = rigBaud;
    if (rigUsbKey != null) this.rigUsbKey = rigUsbKey;
    if (audioInput != null) this.audioInput = audioInput;
    if (grid != null) {
      // Maidenhead style: FN31pr (field and square upper, subsquare lower)
      final g = grid.trim();
      this.grid = g.length <= 4
          ? g.toUpperCase()
          : g.substring(0, 4).toUpperCase() + g.substring(4).toLowerCase();
    }
    if (delayMs != null) wwvDelayMs = delayMs;
    if (freqHz != null) wwvFreqHz = freqHz;
    if (restoreRadio != null) wwvRestoreRadio = restoreRadio;
    notifyListeners();
    final p = await SharedPreferences.getInstance();
    await p.setBool(_kWwvTuneHamlib, wwvTuneHamlib);
    await p.setInt(_kRigModel, this.rigModel);
    await p.setInt(_kRigBaud, this.rigBaud);
    await p.setString(_kRigUsbKey, this.rigUsbKey);
    await p.setString(_kAudioInput, this.audioInput);
    await p.setString(_kGrid, this.grid);
    await p.setDouble(_kWwvDelayMs, wwvDelayMs);
    await p.setInt(_kWwvFreq, wwvFreqHz);
    await p.setBool(_kWwvRestore, wwvRestoreRadio);
  }

  static ThemeMode _parseThemeMode(String? name) => switch (name) {
    'system' => ThemeMode.system,
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.dark, // unset / unrecognised -> default
  };
}
