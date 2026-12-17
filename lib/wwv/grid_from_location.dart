// SPDX-License-Identifier: MIT
// Part of GPS UTC Clock + WWV Decoder: https://github.com/doodlecomms/gps_utc_clock
/// One tap: the phone's location as a Maidenhead grid square, for the WWV
/// path delay. The position is only turned into a grid square (about 5 by
/// 2.5 km); it isn't stored or sent anywhere.
library;

import 'dart:async';

import 'package:geolocator/geolocator.dart';

import 'wwv_signal.dart';

class GridLookupException implements Exception {
  const GridLookupException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Returns the grid square and the position's accuracy in metres (if known).
/// A grid square only needs a rough position, so this takes whatever the
/// phone can give quickly (GPS, Wi-Fi or cell) and works indoors too, falling
/// back to the last known position.
Future<(String grid, double? accuracyM)> gridFromLocation() async {
  if (!await Geolocator.isLocationServiceEnabled()) {
    throw const GridLookupException(
      'Location is turned off. Turn it on in system settings, or type your '
      'grid square.',
    );
  }
  var perm = await Geolocator.checkPermission();
  if (perm == LocationPermission.denied) {
    perm = await Geolocator.requestPermission();
  }
  if (perm == LocationPermission.denied ||
      perm == LocationPermission.deniedForever) {
    throw const GridLookupException(
      'Location permission is needed to find your grid square. You can also '
      'type it.',
    );
  }
  Position? p;
  try {
    p = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.medium,
        timeLimit: Duration(seconds: 20),
      ),
    );
  } on TimeoutException {
    p = null;
  } catch (_) {
    p = null;
  }
  p ??= await Geolocator.getLastKnownPosition();
  if (p == null) {
    throw const GridLookupException(
      'Couldn\'t get a location. Try again near a window, or type your grid '
      'square.',
    );
  }
  final acc = p.accuracy.isFinite && p.accuracy > 0 ? p.accuracy : null;
  return (latLonToGrid(p.latitude, p.longitude), acc);
}
