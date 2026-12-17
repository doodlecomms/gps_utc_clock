/// The correction the app applies to the phone clock, from whichever time
/// source synced most recently: GPS or WWV. Both measure the same thing
/// (how far the phone clock is from UTC), so the newer one wins.
library;

import 'package:flutter/foundation.dart';

import 'gps_time_controller.dart';
import 'wwv/wwv_controller.dart';

enum TimeSource { none, gps, wwv }

class ClockCorrection extends ChangeNotifier {
  ClockCorrection(this.gps, this.wwv) {
    gps.addListener(_update);
    wwv.addListener(_update);
    _update();
  }

  final GpsTimeController gps;
  final WwvController wwv;

  TimeSource source = TimeSource.none;
  Duration offset = Duration.zero;
  DateTime? syncedAt;

  String get sourceLabel => switch (source) {
    TimeSource.gps => 'GPS',
    TimeSource.wwv => 'WWV',
    TimeSource.none => '',
  };

  bool get isSynced => source != TimeSource.none;

  /// Best current estimate of true UTC.
  DateTime trustedUtcNow() => DateTime.now().toUtc().add(offset);

  /// How far apart GPS and WWV are, when both have a result (the newest
  /// WWV attempt counts even if it wasn't applied, unless it was practice).
  Duration? get gpsVsWwv {
    final g = gps.lastSync, w = wwv.lastResult;
    if (g == null || w == null || w.practice) return null;
    return w.offset - g.offset;
  }

  void resetToSystemClock() {
    gps.resetToSystemClock();
    wwv.resetToSystemClock();
  }

  void _update() {
    final g = gps.lastSync, w = wwv.lastSync;
    var src = TimeSource.none;
    if (g != null && (w == null || !w.performedAt.isAfter(g.performedAt))) {
      src = TimeSource.gps;
    } else if (w != null) {
      src = TimeSource.wwv;
    }
    final newOffset = switch (src) {
      TimeSource.gps => g!.offset,
      TimeSource.wwv => w!.offset,
      TimeSource.none => Duration.zero,
    };
    final when = switch (src) {
      TimeSource.gps => g!.performedAt,
      TimeSource.wwv => w!.performedAt,
      TimeSource.none => null,
    };
    if (src == source && newOffset == offset && when == syncedAt) return;
    source = src;
    offset = newOffset;
    syncedAt = when;
    notifyListeners();
  }

  @override
  void dispose() {
    gps.removeListener(_update);
    wwv.removeListener(_update);
    super.dispose();
  }
}
