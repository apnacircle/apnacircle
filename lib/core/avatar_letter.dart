import 'package:flutter/material.dart';

import 'app_colors.dart';

/// Avatar letter for a member's circle avatar (v0.6.34 QA).
///
/// A member name can be empty — an older app version, a blank
/// display name at sign-up, or a hand-written RTDB node — and
/// `name[0]` on an empty string throws a RangeError that crashes
/// the whole screen build (home member list, map markers, alerts
/// centre, chat message info, call screens). Every `name[0]` site
/// must use this: '?' for an empty name, the first character
/// otherwise. Pure, unit-tested.
String avatarLetter(String name) => name.isEmpty ? '?' : name[0];

/// Sunset avatar colour for a member (v0.6.40 Bold Sunset).
///
/// Deterministic: the same key always gets the same colour, so a
/// member's avatar never changes colour between screens or
/// restarts. The key should be the member's stable id (not the
/// display name — a rename must not recolour them). Pure,
/// unit-tested.
Color avatarColorFor(String key) {
  var sum = 0;
  for (final code in key.codeUnits) {
    sum = (sum + code) % 997;
  }
  return AppColors.avatarPalette[sum % AppColors.avatarPalette.length];
}
