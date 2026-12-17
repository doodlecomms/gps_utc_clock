import 'dart:async';

import 'package:flutter/material.dart';

import 'clock_correction.dart';
import 'gps_time_controller.dart';
import 'rig/rig_control.dart';
import 'settings_service.dart';
import 'time_format.dart';
import 'utc_overlay_controller.dart';
import 'wwv/wwv_controller.dart';
import 'wwv/wwv_screen.dart';
import 'wwv/wwv_signal.dart';

/// The whole app is this one screen. A gear icon opens a settings bottom sheet.
class ClockScreen extends StatefulWidget {
  const ClockScreen({
    super.key,
    required this.settings,
    required this.gps,
    required this.wwv,
    required this.rig,
    required this.clock,
    required this.overlay,
  });

  final SettingsService settings;
  final GpsTimeController gps;
  final WwvController wwv;
  final RigControl rig;
  final ClockCorrection clock;
  final UtcOverlayController overlay;

  @override
  State<ClockScreen> createState() => _ClockScreenState();
}

class _ClockScreenState extends State<ClockScreen> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    // One repaint per second keeps both clocks and the "last sync" label live.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  void _openSettings() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _SettingsSheet(
        settings: widget.settings,
        clock: widget.clock,
        overlay: widget.overlay,
      ),
    );
  }

  void _openWwv() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WwvScreen(
          settings: widget.settings,
          wwv: widget.wwv,
          rig: widget.rig,
          gps: widget.gps,
          clock: widget.clock,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Rebuild whenever settings or GPS state change (in addition to the ticker).
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.settings,
        widget.gps,
        widget.wwv,
        widget.clock,
        widget.overlay,
      ]),
      builder: (context, _) {
        final gps = widget.gps;
        final clock = widget.clock;
        final nowUtc = clock.trustedUtcNow();
        final nowLocal = nowUtc.toLocal();

        return Scaffold(
          appBar: AppBar(
            title: const Text('GPS + WWV UTC Clock'),
            actions: [
              IconButton(
                icon: const Icon(Icons.settings),
                tooltip: 'Settings',
                onPressed: _openSettings,
              ),
            ],
          ),
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Builder(
                builder: (context) {
                  final wide =
                      MediaQuery.orientationOf(context) ==
                      Orientation.landscape;
                  // Landscape: same size for both, side by side. Portrait: UTC
                  // emphasised larger, stacked.
                  final utc = _ClockBlock(
                    label: 'UTC',
                    time: formatTime24(nowUtc),
                    // Landscape shows the date once, under LOCAL.
                    caption: wide ? '' : formatDateIso(nowUtc),
                    emphasize: true,
                    digitSize: wide ? 42 : 68,
                  );
                  final local = _ClockBlock(
                    label: 'LOCAL',
                    time: widget.settings.localUse24h
                        ? formatTime24(nowLocal)
                        : formatTime12(nowLocal),
                    caption:
                        '${formatDateIso(nowLocal)}  ·  ${widget.settings.localUse24h ? '24-hour' : '12-hour'}',
                    emphasize: false,
                    digitSize: wide ? 42 : 44,
                  );

                  final forceButton = FilledButton.icon(
                    onPressed: gps.isSyncing ? null : gps.forceGpsFix,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(56),
                      textStyle: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    icon: gps.isSyncing
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2.5),
                          )
                        : const Icon(Icons.satellite_alt),
                    label: Text(
                      gps.isSyncing
                          ? 'Searching…'
                          : (wide ? 'Force GPS Fix' : 'GPS Fix'),
                      maxLines: 1,
                    ),
                  );
                  final wwvButton = FilledButton.tonalIcon(
                    onPressed: _openWwv,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(56),
                      textStyle: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    icon: Icon(
                      widget.wwv.busy ? Icons.graphic_eq : Icons.radio,
                    ),
                    label: Text(widget.wwv.busy ? 'WWV…' : 'WWV Sync'),
                  );
                  final syncPanel = _SyncPanel(
                    gps: gps,
                    wwv: widget.wwv,
                    clock: clock,
                  );

                  if (wide) {
                    // Landscape: clocks side by side, everything top-aligned and
                    // scrollable so nothing is ever clipped.
                    return SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _TimeSourceBanner(clock: clock),
                          const SizedBox(height: 16),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: Alignment.topCenter,
                                  child: utc,
                                ),
                              ),
                              Expanded(
                                child: Align(
                                  alignment: Alignment.topCenter,
                                  child: local,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          // Wide screen: sync info and the button sit side by side.
                          Row(
                            children: [
                              Expanded(child: syncPanel),
                              const SizedBox(width: 12),
                              SizedBox(
                                width: 260,
                                child: Column(
                                  children: [
                                    forceButton,
                                    const SizedBox(height: 8),
                                    wwvButton,
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  }

                  // Portrait: fill the screen, clocks centred. FittedBox lets the
                  // pair shrink rather than overflow on a very short viewport.
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _TimeSourceBanner(clock: clock),
                      Expanded(
                        child: Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                utc,
                                const SizedBox(height: 36),
                                local,
                              ],
                            ),
                          ),
                        ),
                      ),
                      syncPanel,
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(child: forceButton),
                          const SizedBox(width: 10),
                          Expanded(child: wwvButton),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Large, legible, monospaced digits for one clock.
class _ClockBlock extends StatelessWidget {
  const _ClockBlock({
    required this.label,
    required this.time,
    required this.caption,
    required this.emphasize,
    required this.digitSize,
  });

  final String label;
  final String time;
  final String caption;
  final bool emphasize;
  final double digitSize;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 14,
            letterSpacing: 4,
            fontWeight: FontWeight.w700,
            color: emphasize ? scheme.primary : scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 6),
        // scaleDown keeps the digits on one line if the column is narrow.
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            time,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontFamily: 'monospace',
              fontFeatures: const [FontFeature.tabularFigures()],
              fontSize: digitSize,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.5,
              color: scheme.onSurface,
            ),
          ),
        ),
        if (caption.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            caption,
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
        ],
      ],
    );
  }
}

class _TimeSourceBanner extends StatelessWidget {
  const _TimeSourceBanner({required this.clock});
  final ClockCorrection clock;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final synced = clock.isSynced;
    final String text;
    final IconData icon;
    switch (clock.source) {
      case TimeSource.gps:
        text = 'Time from GPS  ·  ${describeSystemClock(clock.offset)}';
        icon = Icons.gps_fixed;
      case TimeSource.wwv:
        final hz = clock.wwv.lastSync?.freqHz ?? 0;
        final band = hz > 0 ? ' ${formatMHz(hz)}' : '';
        text = 'Time from WWV$band  ·  ${describeSystemClock(clock.offset)}';
        icon = Icons.radio;
      case TimeSource.none:
        text = 'System clock  (not checked by GPS or WWV)';
        icon = Icons.gps_off;
    }
    final fg = synced ? scheme.onPrimaryContainer : scheme.onSurfaceVariant;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
      decoration: BoxDecoration(
        color: synced
            ? scheme.primaryContainer
            : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 16, color: fg),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: fg),
            ),
          ),
        ],
      ),
    );
  }
}

/// Last GPS sync, last WWV sync, and how well they agree.
class _SyncPanel extends StatelessWidget {
  const _SyncPanel({required this.gps, required this.wwv, required this.clock});
  final GpsTimeController gps;
  final WwvController wwv;
  final ClockCorrection clock;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: 11, color: scheme.onSurfaceVariant);
    final children = <Widget>[];

    Widget row(IconData icon, String text, {bool active = false}) => Row(
      children: [
        Icon(
          icon,
          size: 16,
          color: active ? scheme.primary : scheme.onSurfaceVariant,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ),
        if (active)
          Text('in use', style: TextStyle(fontSize: 11, color: scheme.primary)),
      ],
    );

    // ---- GPS
    final g = gps.lastSync;
    children.add(
      row(
        Icons.satellite_alt,
        g == null
            ? 'GPS: never synced'
            : 'GPS: ${formatAgo(gps.timeSinceSync ?? Duration.zero)}  ·  ${describeSystemClock(g.offset)}',
        active: clock.source == TimeSource.gps,
      ),
    );
    if (gps.status == SyncStatus.searching) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 6, left: 24),
          child: Row(
            children: [
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${gps.searchMessage}  (30+ s outdoors; won\'t fix indoors)',
                  style: small,
                ),
              ),
            ],
          ),
        ),
      );
    } else if (gps.status == SyncStatus.error) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 4, left: 24),
          child: Text(
            gps.error ?? 'GPS fix failed.',
            style: TextStyle(fontSize: 12, color: scheme.error),
          ),
        ),
      );
    } else if (g != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 2, left: 24),
          child: Text(
            [
              'fix age ${g.fixAgeSeconds}s',
              if (g.accuracyMeters != null)
                '±${g.accuracyMeters!.toStringAsFixed(0)} m',
              g.source,
            ].join('  ·  '),
            style: small,
          ),
        ),
      );
    }

    // ---- WWV
    children.add(const SizedBox(height: 8));
    final w = wwv.lastSync;
    children.add(
      row(
        Icons.radio,
        w == null
            ? 'WWV: never synced'
            : 'WWV: ${formatAgo(wwv.timeSinceSync ?? Duration.zero)}  ·  ${describeSystemClock(w.offset)}',
        active: clock.source == TimeSource.wwv,
      ),
    );
    if (wwv.busy) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 2, left: 24),
          child: Text(wwv.status, style: small),
        ),
      );
    } else if (w != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 2, left: 24),
          child: Text(
            [
              if (w.freqHz > 0) formatMHz(w.freqHz),
              w.station.label,
              w.check.name == 'date'
                  ? 'time code read'
                  : (w.check.name == 'seconds'
                        ? 'minute tone'
                        : 'fraction only'),
            ].join('  ·  '),
            style: small,
          ),
        ),
      );
    }

    // ---- agreement
    final apart = clock.gpsVsWwv;
    if (apart != null) {
      final ms = apart.inMicroseconds.abs() / 1000;
      final ok = ms <= 50;
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'GPS vs WWV: ${ms.toStringAsFixed(0)} ms apart ${ok ? '✓' : '(check the WWV delay setting)'}',
            style: TextStyle(
              fontSize: 12,
              color: ok ? scheme.primary : scheme.error,
            ),
          ),
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }
}

class _SettingsSheet extends StatelessWidget {
  const _SettingsSheet({
    required this.settings,
    required this.clock,
    required this.overlay,
  });

  final SettingsService settings;
  final ClockCorrection clock;
  final UtcOverlayController overlay;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([settings, clock, overlay]),
      builder: (context, _) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Settings',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Local time: 24-hour'),
                  subtitle: Text(
                    settings.localUse24h
                        ? 'Showing HH:mm:ss'
                        : 'Showing hh:mm:ss AM/PM',
                  ),
                  value: settings.localUse24h,
                  onChanged: settings.setLocalUse24h,
                ),
                const Padding(
                  padding: EdgeInsets.only(top: 4, bottom: 4),
                  child: Text(
                    'UTC is always shown in 24-hour format and is never affected '
                    'by this toggle.',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
                const Divider(height: 20),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: EdgeInsets.only(bottom: 8),
                    child: Text(
                      'Appearance',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                SegmentedButton<ThemeMode>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(
                      value: ThemeMode.system,
                      label: Text('System'),
                    ),
                    ButtonSegment(value: ThemeMode.light, label: Text('Light')),
                    ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
                  ],
                  selected: {settings.themeMode},
                  onSelectionChanged: (s) => settings.setThemeMode(s.first),
                ),
                if (overlay.supported) ...[
                  const Divider(height: 20),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Floating UTC chip'),
                    subtitle: Text(
                      overlay.error ??
                          (overlay.active
                              ? 'Showing over other apps. Tap it to expand; '
                                    'toggle off here to hide it.'
                              : 'Show trusted UTC on top of other apps '
                                    '(e.g. JS8Call).'),
                      style: overlay.error != null
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            )
                          : null,
                    ),
                    isThreeLine: true,
                    value: overlay.active,
                    onChanged: (_) => overlay.toggle(),
                  ),
                ],
                if (clock.isSynced) ...[
                  const Divider(height: 24),
                  OutlinedButton.icon(
                    onPressed: () {
                      clock.resetToSystemClock();
                      Navigator.of(context).pop();
                    },
                    icon: const Icon(Icons.restart_alt),
                    label: const Text('Reset to system clock'),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
