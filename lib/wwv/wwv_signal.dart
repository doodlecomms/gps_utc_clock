// SPDX-License-Identifier: MIT
// Part of GPS UTC Clock + WWV Decoder: https://github.com/doodlecomms/gps_utc_clock
/// What WWV and WWVH broadcast, from NIST Special Publication 250-67
/// ("NIST Time and Frequency Radio Stations: WWV, WWVH, and WWVB"), and the
/// geometry used to estimate how long the signal took to arrive.
library;

import 'dart:math' as math;

/// The HF frequencies WWV transmits on, in Hz.
const List<int> kWwvFrequenciesHz = [
  2500000,
  5000000,
  10000000,
  15000000,
  20000000,
  25000000,
];

/// Seconds tick: 5 ms of tone at the start of every second except :29 and :59.
const double kTickSeconds = 0.005;
const double kWwvTickHz = 1000;
const double kWwvhTickHz = 1200;

/// Second :00 carries an 800 ms tone: the station's tick frequency, or
/// 1500 Hz at the top of the hour (both stations).
const double kMinuteToneSeconds = 0.8;
const double kHourToneHz = 1500;

/// 100 Hz subcarrier carrying the BCD time code, one bit per second: the
/// subcarrier is high for 200 ms (0), 500 ms (1) or 800 ms (position marker).
const double kBcdHz = 100;
const List<int> kNoTickSeconds = [29, 59];
const List<int> kMarkerSeconds = [9, 19, 29, 39, 49, 59];

/// Where each bit of the time code sits in the minute, with its weight.
const Map<String, List<(int, int)>> kBcdFields = {
  'yearUnits': [(4, 1), (5, 2), (6, 4), (7, 8)],
  'minutes': [(10, 1), (11, 2), (12, 4), (13, 8), (15, 10), (16, 20), (17, 40)],
  'hours': [(20, 1), (21, 2), (22, 4), (23, 8), (25, 10), (26, 20)],
  'day': [
    (30, 1),
    (31, 2),
    (32, 4),
    (33, 8),
    (35, 10),
    (36, 20),
    (37, 40),
    (38, 80),
    (40, 100),
    (41, 200),
  ],
  'yearTens': [(51, 10), (52, 20), (53, 40), (54, 80)],
};

/// The two stations, with transmitter coordinates (degrees).
enum WwvStation {
  wwv('WWV', 'Fort Collins, CO', kWwvTickHz, 40.678, -105.047),
  wwvh('WWVH', 'Kekaha, Kauai, HI', kWwvhTickHz, 21.988, -159.763);

  const WwvStation(this.label, this.place, this.tickHz, this.lat, this.lon);
  final String label;
  final String place;
  final double tickHz;
  final double lat;
  final double lon;
}

const double _earthKm = 6371.0;
const double _layerKm = 300.0; // F2 layer height for the hop model
const double _lightKmPerS = 299792.458;

/// Centre of a 4- or 6-character Maidenhead grid square, or null if [grid]
/// isn't one.
(double lat, double lon)? gridToLatLon(String grid) {
  final g = grid.trim().toUpperCase();
  bool isLetter(int i, String max) =>
      g.codeUnitAt(i) >= 65 && g.codeUnitAt(i) <= max.codeUnitAt(0);
  bool isDigit(int i) => g.codeUnitAt(i) >= 48 && g.codeUnitAt(i) <= 57;
  if (g.length < 4 || !isLetter(0, 'R') || !isLetter(1, 'R')) return null;
  if (!isDigit(2) || !isDigit(3)) return null;
  var lon = (g.codeUnitAt(0) - 65) * 20.0 - 180 + (g.codeUnitAt(2) - 48) * 2;
  var lat = (g.codeUnitAt(1) - 65) * 10.0 - 90 + (g.codeUnitAt(3) - 48);
  if (g.length >= 6 && isLetter(4, 'X') && isLetter(5, 'X')) {
    lon += (g.codeUnitAt(4) - 65) * (2 / 24) + 1 / 24;
    lat += (g.codeUnitAt(5) - 65) * (1 / 24) + 1 / 48;
  } else {
    lon += 1;
    lat += 0.5;
  }
  return (lat, lon);
}

/// The 6-character Maidenhead grid square (e.g. "EM12kp") containing a
/// position. Subsquare letters are lower case, as hams write them.
String latLonToGrid(double lat, double lon) {
  // keep inside the grid (the north pole and the date line belong to the
  // last square, not one past it)
  final la = (lat.clamp(-90.0, 90.0) + 90).clamp(0.0, 180.0 - 1e-9);
  final lo = (((lon + 180) % 360) + 360) % 360;
  final fieldLon = (lo / 20).floor(), fieldLat = (la / 10).floor();
  final squareLon = ((lo % 20) / 2).floor(), squareLat = (la % 10).floor();
  final subLon = ((lo % 2) * 12).floor(), subLat = ((la % 1) * 24).floor();
  return String.fromCharCodes([
    65 + fieldLon,
    65 + fieldLat,
    48 + squareLon,
    48 + squareLat,
    97 + subLon,
    97 + subLat,
  ]);
}

double greatCircleKm(double lat1, double lon1, double lat2, double lon2) {
  double rad(double d) => d * math.pi / 180;
  final dLat = rad(lat2 - lat1), dLon = rad(lon2 - lon1);
  final a =
      math.pow(math.sin(dLat / 2), 2) +
      math.cos(rad(lat1)) *
          math.cos(rad(lat2)) *
          math.pow(math.sin(dLon / 2), 2);
  return 2 * _earthKm * math.asin(math.min(1.0, math.sqrt(a)));
}

/// Rough sky-wave travel time from [station] to [grid], in seconds: the
/// fewest F2 hops of at most ~4000 km, each a straight climb to a 300 km
/// layer and back down. 0 when the grid square isn't valid.
double pathDelaySeconds(String grid, WwvStation station) {
  final here = gridToLatLon(grid);
  if (here == null) return 0;
  final d = greatCircleKm(here.$1, here.$2, station.lat, station.lon);
  final hops = math.max(1, (d / 4000).ceil());
  final halfAngle = d / hops / 2 / _earthKm;
  const r1 = _earthKm, r2 = _earthKm + _layerKm;
  final leg = math.sqrt(r1 * r1 + r2 * r2 - 2 * r1 * r2 * math.cos(halfAngle));
  return 2 * hops * leg / _lightKmPerS;
}

/// Which bands are usually best for WWV at a given UTC hour, best first: low
/// bands at night, high bands by day (a rough North American rule of thumb).
List<int> wwvFrequenciesBestFirst(DateTime utc) {
  final h = utc.toUtc().hour;
  final night = h >= 2 && h < 12; // roughly 9 pm - 7 am in the continental US
  return night
      ? [5000000, 10000000, 2500000, 15000000, 20000000, 25000000]
      : [10000000, 15000000, 5000000, 20000000, 25000000, 2500000];
}

String formatMHz(int hz) {
  final mhz = hz / 1e6;
  return mhz == mhz.roundToDouble()
      ? '${mhz.toStringAsFixed(0)} MHz'
      : '${mhz.toStringAsFixed(1)} MHz';
}
