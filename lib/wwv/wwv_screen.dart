// SPDX-License-Identifier: MIT
// Part of GPS UTC Clock + WWV Decoder: https://github.com/doodlecomms/gps_utc_clock
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../audio/audio_input.dart';
import '../clock_correction.dart';
import '../gps_time_controller.dart';
import '../rig/rig_control.dart';
import '../settings_service.dart';
import '../time_format.dart';
import 'wwv_controller.dart';
import 'grid_from_location.dart';
import 'wwv_decoder.dart';
import 'wwv_signal.dart';

/// Sync the clock from WWV / WWVH heard on a shortwave radio.
class WwvScreen extends StatefulWidget {
  const WwvScreen({
    super.key,
    required this.settings,
    required this.wwv,
    required this.rig,
    required this.gps,
    required this.clock,
  });

  final SettingsService settings;
  final WwvController wwv;
  final RigControl rig;
  final GpsTimeController gps;
  final ClockCorrection clock;

  @override
  State<WwvScreen> createState() => _WwvScreenState();
}

class _WwvScreenState extends State<WwvScreen> {
  List<AudioDevice> _inputs = const [];
  List<UsbSerialDevice> _usb = const [];
  List<RigModelEntry> _models = const [];
  String? _rigInfo;
  bool _rigBusy = false;
  bool _gridBusy = false;

  /// Where the selected radio model can receive (Hamlib), for greying out
  /// WWV frequencies it can't reach. Empty = not known.
  List<(double, double)> _ranges = const [];
  int _rangesModel = -1;
  late final TextEditingController _grid = TextEditingController(
    text: widget.settings.grid,
  );
  late final TextEditingController _delay = TextEditingController(
    text: widget.settings.wwvDelayMs.toStringAsFixed(1),
  );

  SettingsService get s => widget.settings;
  WwvController get wwv => widget.wwv;
  RigControl get rig => widget.rig;

  @override
  void initState() {
    super.initState();
    _refreshInputs();
    if (s.wwvTuneHamlib) _refreshRig();
  }

  @override
  void dispose() {
    _grid.dispose();
    _delay.dispose();
    super.dispose();
  }

  Future<void> _refreshInputs() async {
    try {
      final seen = <String>{};
      final list = [
        for (final d in await AudioInput.devices())
          if (seen.add('${d.typeName}:${d.name}')) d,
      ];
      if (mounted) setState(() => _inputs = list);
    } catch (_) {}
  }

  Future<void> _refreshRig() async {
    try {
      final usb = await rig.usbDevices();
      final models = await rig.models();
      final ranges = await rig.rxRanges(s.rigModel);
      if (mounted) {
        setState(() {
          _usb = usb;
          _models = models;
          _ranges = ranges;
          _rangesModel = s.rigModel;
        });
        // a saved frequency this radio can't reach falls back to Auto
        if (s.wwvFreqHz != 0 && !_reachable(s.wwvFreqHz)) {
          await s.updateWwv(freqHz: 0);
        }
      }
    } on RigException catch (e) {
      if (mounted) setState(() => _rigInfo = e.message);
    }
  }

  void _snack(String msg) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

  // ------------------------------------------------------------- rig test

  Future<void> _connectRig() async {
    setState(() {
      _rigBusy = true;
      _rigInfo = null;
    });
    try {
      UsbSerialDevice? dev;
      if (s.rigModel != kRigModelDummy) {
        final devices = await rig.usbDevices();
        if (devices.isEmpty) {
          throw RigException('No USB serial (CAT) cable found');
        }
        dev = devices.firstWhere(
          (d) => d.key == s.rigUsbKey,
          orElse: () => devices.first,
        );
        if (!dev.hasPermission &&
            !await rig.requestUsbPermission(dev.deviceId)) {
          throw RigException('USB permission was not given');
        }
        await s.updateWwv(rigUsbKey: dev.key);
      }
      await rig.connect(model: s.rigModel, device: dev, baud: s.rigBaud);
      await _readRig();
    } on RigException catch (e) {
      _rigInfo = e.message;
    } finally {
      if (mounted) setState(() => _rigBusy = false);
    }
  }

  Future<void> _readRig() async {
    try {
      final f = await rig.getFreq();
      final (m, w) = await rig.getMode();
      _rigInfo =
          'Radio reports ${(f / 1e6).toStringAsFixed(4)} MHz ${RigMode.name(m)}'
          '${w > 0 ? ' (${(w / 1000).toStringAsFixed(1)} kHz filter)' : ''}';
    } on RigException catch (e) {
      _rigInfo = 'Connected, but reading the radio failed: ${e.message}';
    }
    if (mounted) setState(() {});
  }

  Future<void> _pickModel() async {
    if (_models.isEmpty) await _refreshRig();
    if (!mounted || _models.isEmpty) {
      _snack(rig.loadError ?? 'Hamlib is not available');
      return;
    }
    final picked = await showDialog<RigModelEntry>(
      context: context,
      builder: (_) => _ModelPicker(models: _models, current: s.rigModel),
    );
    if (picked != null && picked.id != s.rigModel) {
      if (rig.connected) await rig.disconnect();
      await s.updateWwv(rigModel: picked.id);
      final ranges = await rig.rxRanges(picked.id);
      _ranges = ranges;
      _rangesModel = picked.id;
      if (s.wwvFreqHz != 0 && !_reachable(s.wwvFreqHz)) {
        await s.updateWwv(freqHz: 0);
      }
      setState(() => _rigInfo = null);
    }
  }

  String get _modelLabel {
    for (final m in _models) {
      if (m.id == s.rigModel) return m.label;
    }
    return switch (s.rigModel) {
      kRigModelFt857 => 'Yaesu FT-857',
      kRigModelDummy => 'Hamlib Dummy (no radio)',
      _ => 'Hamlib model ${s.rigModel}',
    };
  }

  // -------------------------------------------------------------- actions

  Future<void> _start() async {
    final g = _grid.text.trim();
    if (g != s.grid) await s.updateWwv(grid: g);
    final d = double.tryParse(_delay.text.trim());
    if (d != null && d != s.wwvDelayMs) await s.updateWwv(delayMs: d);
    await wwv.start();
    if (!mounted) return;
    final r = wwv.lastResult;
    if (wwv.phase == WwvPhase.done && r != null && r.applied) {
      _snack('Clock now set from WWV: ${describeSystemClock(r.offset)}');
    }
  }

  Future<void> _calibrate() async {
    final g = widget.gps.lastSync;
    if (g == null) return;
    final v = await wwv.calibrateAgainst(-g.offset.inMicroseconds / 1e6);
    if (v != null && mounted) {
      _delay.text = v.toStringAsFixed(1);
      _snack('Radio + audio delay set to ${v.toStringAsFixed(1)} ms');
      setState(() {});
    }
  }

  // ------------------------------------------------------------------ UI

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([s, wwv, rig, widget.clock]),
      builder: (context, _) {
        final busy = wwv.busy;
        return Scaffold(
          appBar: AppBar(title: const Text('WWV Time Sync')),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                _CurrentSource(clock: widget.clock),
                const SizedBox(height: 12),
                if (busy ||
                    wwv.phase == WwvPhase.done ||
                    wwv.phase == WwvPhase.failed) ...[
                  _LivePanel(wwv: wwv),
                  const SizedBox(height: 12),
                ],
                if (!busy && wwv.lastResult != null) ...[
                  _ResultCard(
                    info: wwv.lastResult!,
                    wwv: wwv,
                    canCalibrate:
                        widget.gps.lastSync != null &&
                        !wwv.lastResult!.practice &&
                        wwv.lastResult!.check != WwvCheck.fraction,
                    onCalibrate: _calibrate,
                  ),
                  const SizedBox(height: 12),
                ],
                if (busy && wwv.canUseNow) ...[
                  FilledButton.icon(
                    onPressed: wwv.useNow,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(56),
                      textStyle: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    icon: const Icon(Icons.check),
                    label: const Text('Stop & use result'),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.icon(
                  onPressed: busy
                      ? wwv.stop
                      : (s.wwvTuneHamlib && _noWwv() ? null : _start),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(56),
                    textStyle: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                    ),
                    backgroundColor: busy
                        ? Theme.of(context).colorScheme.error
                        : null,
                  ),
                  icon: Icon(busy ? Icons.stop : Icons.play_arrow),
                  label: Text(
                    busy
                        ? (wwv.canUseNow ? 'Cancel' : 'Stop')
                        : (s.audioInput == 'practice'
                              ? 'Start practice'
                              : 'Start WWV sync'),
                  ),
                ),
                const SizedBox(height: 20),
                IgnorePointer(
                  ignoring: busy,
                  child: Opacity(
                    opacity: busy ? 0.5 : 1,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: _setup(context),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  List<Widget> _setup(BuildContext context) {
    final theme = Theme.of(context);
    final small = TextStyle(
      fontSize: 12,
      color: theme.colorScheme.onSurfaceVariant,
    );
    final hamlib = s.wwvTuneHamlib;
    final practice = s.audioInput == 'practice';

    return [
      Text('Tuning', style: theme.textTheme.titleMedium),
      const SizedBox(height: 8),
      SegmentedButton<bool>(
        segments: const [
          ButtonSegment(
            value: false,
            label: Text('Manual'),
            icon: Icon(Icons.tune),
          ),
          ButtonSegment(
            value: true,
            label: Text('Hamlib CAT'),
            icon: Icon(Icons.usb),
          ),
        ],
        selected: {hamlib},
        onSelectionChanged: (v) async {
          await s.updateWwv(tuneHamlib: v.first);
          if (v.first) _refreshRig();
        },
      ),
      const SizedBox(height: 6),
      Text(
        hamlib
            ? 'The app tunes the radio over its USB CAT cable'
                  '${s.wwvRestoreRadio ? ' and puts the frequency and mode back afterwards' : ''}. '
                  'Receive only: it has no transmit command, keeps RTS/DTR low, '
                  'and stops if the radio keys up.'
            : 'Tune the radio yourself to a WWV frequency in AM (or USB on the carrier), '
                  'then press Start. The app only listens.',
        style: small,
      ),
      if (hamlib) ...[
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Radio'),
          subtitle: Text(_modelLabel),
          trailing: const Text('Change…'),
          onTap: _pickModel,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Put the radio back when done'),
          subtitle: const Text(
            'Return to the frequency and mode it was on before the sync',
          ),
          value: s.wwvRestoreRadio,
          onChanged: (v) => s.updateWwv(restoreRadio: v),
        ),
        if (s.rigModel != kRigModelDummy)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('CAT cable'),
            subtitle: Text(
              _usb.isEmpty
                  ? 'No USB serial device found — plug in the radio'
                  : _usb
                        .map(
                          (d) =>
                              d.key == s.rigUsbKey ? '${d.label} ✓' : d.label,
                        )
                        .join('\n'),
            ),
            trailing: IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: _refreshRig,
            ),
          ),
        Row(
          children: [
            const Text('Baud'),
            const SizedBox(width: 12),
            DropdownButton<int>(
              value: s.rigBaud,
              items: const [0, 4800, 9600, 19200, 38400, 57600, 115200]
                  .map(
                    (b) => DropdownMenuItem(
                      value: b,
                      child: Text(b == 0 ? 'Radio default' : '$b'),
                    ),
                  )
                  .toList(),
              onChanged: (b) async {
                if (rig.connected) await rig.disconnect();
                await s.updateWwv(rigBaud: b);
              },
            ),
            const Spacer(),
            OutlinedButton(
              onPressed: _rigBusy
                  ? null
                  : (rig.connected ? _readRig : _connectRig),
              child: Text(rig.connected ? 'Read radio' : 'Test connection'),
            ),
          ],
        ),
        if (_rigInfo != null || rig.connected)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              [
                if (rig.connected) 'Connected: ${rig.connectedLabel}',
                ?_rigInfo,
              ].join('\n'),
              style: small,
            ),
          ),
      ],
      const SizedBox(height: 16),
      Text('Frequency', style: theme.textTheme.titleMedium),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          if (hamlib)
            ChoiceChip(
              label: const Text('Auto'),
              selected: s.wwvFreqHz == 0,
              onSelected: _noWwv() ? null : (_) => s.updateWwv(freqHz: 0),
            ),
          for (final hz in kWwvFrequenciesHz)
            ChoiceChip(
              label: Text(formatMHz(hz)),
              selected: s.wwvFreqHz == hz,
              onSelected: _reachable(hz) ? (_) => wwv.listenOn(hz) : null,
            ),
        ],
      ),
      if (hamlib && _noWwv())
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            '$_modelLabel can\'t receive WWV: it only tunes inside the ham '
            'bands, and every WWV frequency is outside them. Use a radio with '
            'general-coverage receive (e.g. FT-857D), or switch to Manual and '
            'listen on a shortwave receiver.',
            style: TextStyle(fontSize: 13, color: theme.colorScheme.error),
          ),
        )
      else if (hamlib && _unreachable().isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            '$_modelLabel can\'t receive ${_unreachable().map(formatMHz).join(', ')} '
            '(it covers ${_rangesText()}), so those are greyed out.',
            style: small,
          ),
        ),
      if (hamlib && wwv.radioNote.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            wwv.radioNote,
            style: TextStyle(fontSize: 12, color: theme.colorScheme.primary),
          ),
        ),
      const SizedBox(height: 4),
      if (!(hamlib && _noWwv()))
        Text(
          hamlib
              ? (s.wwvFreqHz == 0
                    ? 'Auto tries each band for 10 s, best for the time of day first '
                          '(now: ${_bestNow()}).'
                    : 'Tapping a frequency tunes the radio there now so you can listen.')
              : 'Which frequency your radio is on (for the record). Usually best now: '
                    '${_bestNow()}.',
          style: small,
        ),
      if (wwv.error != null && !wwv.busy && wwv.phase != WwvPhase.failed)
        Text(
          wwv.error!,
          style: TextStyle(fontSize: 12, color: theme.colorScheme.error),
        ),
      const SizedBox(height: 16),
      Text('Audio input', style: theme.textTheme.titleMedium),
      const SizedBox(height: 4),
      DropdownButton<String>(
        isExpanded: true,
        value: _audioValue(),
        items: [
          const DropdownMenuItem(
            value: '',
            child: Text('Automatic (USB audio if plugged in)'),
          ),
          for (final d in _inputs)
            DropdownMenuItem(
              value: '${d.typeName}:${d.name}',
              child: Text(d.label),
            ),
          const DropdownMenuItem(
            value: 'practice',
            child: Text('Practice (simulated WWV, no radio)'),
          ),
        ],
        onChanged: (v) => s.updateWwv(audioInput: v ?? ''),
        onTap: _refreshInputs,
      ),
      Text(
        practice
            ? 'Practice plays a made-up WWV signal with a random clock error, so you can see '
                  'how a sync works. It never changes the clock.'
            : 'Best: the radio\'s USB audio or a USB sound card (DigiRig). Or just pick the phone '
                  'microphone and hold the phone near the radio\'s speaker — that works too, '
                  'with a few ms of extra delay (calibrate it against GPS).',
        style: small,
      ),
      const SizedBox(height: 16),
      Text('Accuracy', style: theme.textTheme.titleMedium),
      const SizedBox(height: 8),
      TextField(
        controller: _grid,
        textCapitalization: TextCapitalization.characters,
        decoration: InputDecoration(
          labelText: 'Your grid square',
          hintText: 'e.g. FN31pr',
          helperText: _pathHelp(),
          helperMaxLines: 2,
          border: const OutlineInputBorder(),
          isDense: true,
          suffixIcon: _gridBusy
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : IconButton(
                  icon: const Icon(Icons.my_location),
                  tooltip: 'Get my grid square from GPS',
                  onPressed: _gridFromGps,
                ),
        ),
        onChanged: (v) {
          setState(() {});
          if (v.trim().isEmpty || gridToLatLon(v) != null) {
            s.updateWwv(grid: v);
          }
        },
        onSubmitted: (v) => s.updateWwv(grid: v),
      ),
      Row(
        children: [
          Expanded(
            child: Text(
              'Tap the target to fill it in from GPS. It corrects for the '
              'time WWV\'s signal takes to reach you.',
              style: small,
            ),
          ),
          TextButton(onPressed: _whyGrid, child: const Text('Why?')),
        ],
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _delay,
        keyboardType: const TextInputType.numberWithOptions(
          decimal: true,
          signed: true,
        ),
        decoration: const InputDecoration(
          labelText: 'Radio + audio delay',
          suffixText: 'ms',
          helperMaxLines: 2,
          helperText:
              'Your receiver\'s own delay. Best set with "Calibrate delay to GPS".',
          border: OutlineInputBorder(),
          isDense: true,
        ),
        onSubmitted: (v) {
          final d = double.tryParse(v.trim());
          if (d != null) s.updateWwv(delayMs: d);
        },
      ),
    ];
  }

  /// The three best WWV frequencies for now that this radio can receive.
  String _bestNow() => wwvFrequenciesBestFirst(
    DateTime.now().toUtc(),
  ).where(_reachable).take(3).map(formatMHz).join(', ');

  bool _reachable(int hz) =>
      !s.wwvTuneHamlib ||
      _rangesModel != s.rigModel ||
      RigControl.covers(_ranges, hz);

  /// The selected radio can't reach any WWV frequency.
  bool _noWwv() => _unreachable().length == kWwvFrequenciesHz.length;

  List<int> _unreachable() => [
    for (final hz in kWwvFrequenciesHz)
      if (!_reachable(hz)) hz,
  ];

  String _rangesText() => _ranges
      .map(
        (r) =>
            '${(r.$1 / 1e6).toStringAsFixed(1)}–${(r.$2 / 1e6).toStringAsFixed(1)} MHz',
      )
      .join(', ');

  String _audioValue() {
    final v = s.audioInput;
    if (v == '' || v == 'practice') return v;
    return _inputs.any((d) => '${d.typeName}:${d.name}' == v) ? v : '';
  }

  String _pathHelp() {
    final g = _grid.text.trim();
    if (g.isEmpty) return 'Not set: travel time not allowed for';
    final here = gridToLatLon(g);
    if (here == null) return 'Not a grid square (like FN31 or FN31pr)';
    final km = greatCircleKm(
      here.$1,
      here.$2,
      WwvStation.wwv.lat,
      WwvStation.wwv.lon,
    );
    final ms = pathDelaySeconds(g, WwvStation.wwv) * 1000;
    return '${km.round()} km from WWV: signal takes ≈ ${ms.toStringAsFixed(1)} ms';
  }

  Future<void> _gridFromGps() async {
    setState(() => _gridBusy = true);
    try {
      final (grid, acc) = await gridFromLocation();
      _grid.text = grid;
      await s.updateWwv(grid: grid);
      _snack(
        'Grid square $grid'
        '${acc != null ? ' (location ±${acc.round()} m)' : ''}',
      );
    } on GridLookupException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('Couldn\'t get your location: $e');
    } finally {
      if (mounted) setState(() => _gridBusy = false);
    }
  }

  void _whyGrid() {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Why a grid square?'),
        content: const SingleChildScrollView(
          child: Text(
            'WWV broadcasts from Fort Collins, Colorado (WWVH from Kauai, '
            'Hawaii). Radio waves are fast but not instant: the signal bounces '
            'off the ionosphere on its way to you and arrives a few '
            'milliseconds after it was sent — about 1 ms for every 300 km, '
            'roughly 8–10 ms on the East Coast.\n\n'
            'Without knowing where you are, the app would see every tick that '
            'much late and think your phone\'s clock is fast by the same '
            'amount. Your grid square tells it how far the signal travelled, '
            'so it can take that time off.\n\n'
            'It only needs to be roughly right: the 4-character square (like '
            'FN31) is already good to a fraction of a millisecond, and the '
            'GPS button fills in all 6. Without one, the result is still far '
            'better than the 2 seconds most digital modes need — just a few '
            'milliseconds less exact.\n\n'
            'Your location is only turned into the grid square. It stays on '
            'this phone and is never sent anywhere.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }
}

/// Which time source the clock currently uses, and the system clock error.
class _CurrentSource extends StatelessWidget {
  const _CurrentSource({required this.clock});
  final ClockCorrection clock;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = switch (clock.source) {
      TimeSource.none => 'Clock is using the system clock (not checked)',
      _ =>
        'Clock is using time from ${clock.sourceLabel} '
            '(${formatAgo(DateTime.now().difference(clock.syncedAt!))}) · '
            '${describeSystemClock(clock.offset)}',
    };
    return Text(
      text,
      style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
    );
  }
}

class _LivePanel extends StatelessWidget {
  const _LivePanel({required this.wwv});
  final WwvController wwv;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: 12, color: scheme.onSurfaceVariant);
    final level = ((wwv.levelDbfs + 70) / 70).clamp(0.0, 1.0);
    final ticks = (wwv.tickSnr / 40).clamp(0.0, 1.0);
    final r = wwv.live;
    final failed = wwv.phase == WwvPhase.failed;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [
              if (wwv.freqHz > 0) formatMHz(wwv.freqHz),
              if (wwv.modeName.isNotEmpty) wwv.modeName,
              if (wwv.audioLabel.isNotEmpty) wwv.audioLabel,
            ].join('  ·  '),
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          Text(
            failed ? (wwv.error ?? 'Failed') : wwv.status,
            style: TextStyle(fontSize: 13, color: failed ? scheme.error : null),
          ),
          if (wwv.busy) ...[
            const SizedBox(height: 10),
            _Meter(
              label: 'Audio',
              value: level,
              text: '${wwv.levelDbfs.toStringAsFixed(0)} dBFS',
            ),
            const SizedBox(height: 6),
            _Meter(
              label: 'Ticks',
              value: ticks,
              text: wwv.tickSnr.toStringAsFixed(1),
            ),
            if (wwv.listenedS > 0) ...[
              const SizedBox(height: 6),
              _Meter(
                label: 'Time',
                value: (wwv.listenedS / WwvController.maxListenS).clamp(
                  0.0,
                  1.0,
                ),
                text: '${wwv.listenedS.round()} s',
              ),
            ],
          ],
          if (wwv.fold.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              'One second of audio, averaged (the tick should stand out as one spike)',
              style: small,
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 60,
              width: double.infinity,
              child: CustomPaint(
                painter: _FoldPainter(
                  wwv.fold,
                  scheme.primary,
                  scheme.outlineVariant,
                ),
              ),
            ),
          ],
          if (wwv.scan.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Bands tried: ${wwv.scan.map((e) => '${formatMHz(e.$1)} ${e.$2 < 0 ? "(radio wouldn't tune)" : e.$2.toStringAsFixed(0)}').join(', ')}',
              style: small,
            ),
          ],
          if (r != null && r.ok) ...[
            const SizedBox(height: 8),
            Text(
              [
                '${r.station.label} heard',
                r.minuteFound ? 'minute tone ✓' : 'minute tone …',
                if (r.bcd != null) 'time code ${r.bcd}' else 'time code …',
              ].join('  ·  '),
              style: small,
            ),
          ],
        ],
      ),
    );
  }
}

class _Meter extends StatelessWidget {
  const _Meter({required this.label, required this.value, required this.text});
  final String label;
  final double value;
  final String text;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      SizedBox(
        width: 48,
        child: Text(label, style: const TextStyle(fontSize: 12)),
      ),
      Expanded(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(value: value, minHeight: 8),
        ),
      ),
      SizedBox(
        width: 72,
        child: Text(
          text,
          textAlign: TextAlign.right,
          style: const TextStyle(fontSize: 12),
        ),
      ),
    ],
  );
}

class _FoldPainter extends CustomPainter {
  _FoldPainter(this.fold, this.color, this.grid);
  final List<double> fold;
  final Color color;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    final g = Paint()
      ..color = grid
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(0, size.height - 0.5),
      Offset(size.width, size.height - 0.5),
      g,
    );
    final maxV = fold.fold<double>(1e-9, math.max);
    final path = Path();
    for (var i = 0; i < fold.length; i++) {
      final x = i / (fold.length - 1) * size.width;
      final y =
          size.height - (fold[i] / maxV).clamp(0.0, 1.0) * (size.height - 2);
      i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_FoldPainter old) => !identical(old.fold, fold);
}

class _ResultCard extends StatelessWidget {
  const _ResultCard({
    required this.info,
    required this.wwv,
    required this.canCalibrate,
    required this.onCalibrate,
  });
  final WwvSyncInfo info;
  final WwvController wwv;
  final bool canCalibrate;
  final VoidCallback onCalibrate;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: 12, color: scheme.onSurfaceVariant);
    final ms = info.errorS * 1000;
    final abs = ms.abs();
    final amount = abs < 1000
        ? '${abs.toStringAsFixed(1)} ms'
        : '${(abs / 1000).toStringAsFixed(3)} s';
    final headline = abs < 0.5
        ? 'System clock is on time'
        : 'System clock is $amount ${ms > 0 ? 'fast' : 'slow'}';
    final inUse = info.applied && wwv.lastSync?.performedAt == info.performedAt;

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              info.practice
                  ? 'Practice result (simulated WWV)'
                  : 'Result from WWV',
              style: small,
            ),
            const SizedBox(height: 2),
            Text(headline, style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 6),
            Text(
              [
                '${info.station.label}${info.freqHz > 0 ? ' on ${formatMHz(info.freqHz)}' : ''}',
                info.checkText,
                'tick strength ${info.snr.toStringAsFixed(0)}, spread ±${info.spreadMs.toStringAsFixed(1)} ms',
                if (info.bcd != null) 'time code: ${info.bcd}',
                if (info.pathDelayS > 0)
                  'path delay ${(info.pathDelayS * 1000).toStringAsFixed(1)} ms allowed for',
                '${info.secondsHeard.round()} s of audio',
              ].join('\n'),
              style: small,
            ),
            if (info.practice && info.practiceTrueErrorS != null) ...[
              const SizedBox(height: 6),
              Text(
                'The simulator set the error to ${(info.practiceTrueErrorS! * 1000).toStringAsFixed(1)} ms: '
                'the decoder was ${((info.errorS - info.practiceTrueErrorS!) * 1000).abs().toStringAsFixed(1)} ms out.',
                style: TextStyle(fontSize: 12, color: scheme.primary),
              ),
            ],
            if (info.note.isNotEmpty && !info.practice) ...[
              const SizedBox(height: 6),
              Text(
                info.note,
                style: TextStyle(
                  fontSize: 12,
                  color: info.applied ? null : scheme.error,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                if (inUse)
                  Chip(
                    avatar: Icon(Icons.check, size: 16, color: scheme.primary),
                    label: const Text('Clock is using this'),
                  ),
                if (!info.practice &&
                    !info.applied &&
                    info.check != WwvCheck.fraction)
                  OutlinedButton(
                    onPressed: () => wwv.applyResult(info),
                    child: const Text('Use anyway'),
                  ),
                if (canCalibrate)
                  TextButton(
                    onPressed: onCalibrate,
                    child: const Text('Calibrate delay to GPS'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ModelPicker extends StatefulWidget {
  const _ModelPicker({required this.models, required this.current});
  final List<RigModelEntry> models;
  final int current;

  @override
  State<_ModelPicker> createState() => _ModelPickerState();
}

class _ModelPickerState extends State<_ModelPicker> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final q = _q.toLowerCase();
    final list = widget.models
        .where((m) => q.isEmpty || m.label.toLowerCase().contains(q))
        .toList();
    return AlertDialog(
      title: Text('Radio model (${widget.models.length} HF radios)'),
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      content: SizedBox(
        width: 400,
        height: 460,
        child: Column(
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'FT-857, IC-7300, FT-891…',
                isDense: true,
              ),
              onChanged: (v) => setState(() => _q = v),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final m = list[i];
                  return ListTile(
                    dense: true,
                    selected: m.id == widget.current,
                    title: Text(m.label),
                    subtitle: Text('Hamlib ${m.id}'),
                    onTap: () => Navigator.pop(context, m),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
