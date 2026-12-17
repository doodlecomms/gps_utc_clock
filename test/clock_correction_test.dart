import 'package:flutter_test/flutter_test.dart';
import 'package:gps_utc_clock/time_format.dart';

void main() {
  group('describeSystemClock (offset = true UTC - system clock)', () {
    test('system clock behind -> slow', () {
      expect(
        describeSystemClock(const Duration(milliseconds: 215)),
        'system clock 215 ms slow',
      );
    });
    test('system clock ahead -> fast', () {
      expect(
        describeSystemClock(const Duration(milliseconds: -1300)),
        'system clock 1.30 s fast',
      );
    });
    test('zero -> on time', () {
      expect(describeSystemClock(Duration.zero), 'system clock on time');
    });
  });
}
