// Office hours (v0.6.37) — pure logic, no Firebase, no widgets,
// so all of it is unit-testable.
//
// WHAT IT IS: an office circle is a circle where a head monitors
// workers ONLY during set office hours. After hours the circle
// closes COMPLETELY (user's words, 29 Nov 2026: "Time ke baad
// koi chat, koi SOS nahi" + "sara system close ho jaye"): no
// location monitoring, no chat, no calls, no SOS in that circle
// until the next day's start time, when it auto-activates again.
// The shutdown is PER OFFICE CIRCLE ONLY — a person in both an
// office circle and a family circle keeps full family-circle
// function (chat, calls, SOS, location) after hours.
//
// STORAGE (RTDB, no rules change needed — see the notes on each
// write site):
// * Hours live under `circles/{id}/info/office` — the `info`
//   node is creator-writable (rules v6/v7), so only the head
//   (creator) can set or change them.
// * Consent lives on each worker's OWN member node as
//   `officeConsent: {status, version}` — a member may update
//   their own node (rules v5), so only the worker themself can
//   accept / decline / withdraw. The head can never write
//   another member's consent.
// * Consent is bound to the hours VERSION: when the head changes
//   the hours, the version changes, and every old consent goes
//   stale (pending) automatically — the head never needs to
//   reset consent fields they cannot write. The worker re-accepts
//   the new hours.
//
// ENFORCEMENT IS CLIENT-SIDE (honest limit, same trust model as
// the rest of the app — locks and alerts are also enforced on
// member phones): every genuine client gates location upload,
// the head's Map, chat, calls and SOS on the checks below. A
// modified or very old client could still write, but all genuine
// clients refuse — and the head's side ALSO hides workers when
// closed, so a stale client uploading cannot be seen.
// Time comes from the phone's LOCAL clock (`DateTime.now()`),
// never the server — a worker's phone with a wrong clock sees a
// wrong window, same as every other local-time feature.

/// Office hours for one circle, as stored under
/// `circles/{id}/info/office`.
class OfficeHoursConfig {
  const OfficeHoursConfig({
    required this.startMinutes,
    required this.endMinutes,
    required this.days,
    required this.version,
  });

  /// Minutes after midnight the office opens (0..1439).
  final int startMinutes;

  /// Minutes after midnight the office closes (0..1439).
  final int endMinutes;

  /// Working days as [DateTime.weekday] values (Mon = 1 .. Sun = 7).
  final Set<int> days;

  /// Milliseconds since epoch when the head last set the hours.
  /// Consent is bound to this: a worker's consent is current only
  /// when its version equals this one.
  final int version;

  /// Default working days: Monday–Friday.
  static const Set<int> defaultDays = {1, 2, 3, 4, 5};

  /// True when the window crosses midnight (e.g. night shift
  /// 22:00–06:00).
  bool get isOvernight => endMinutes < startMinutes;

  /// True when start == end: open 24 hours on working days.
  bool get isAllDay => endMinutes == startMinutes;

  /// True when these hours are open at [now] (local time).
  /// The window belongs to the day it STARTS: a night shift
  /// starting Monday 22:00 is still open Tuesday 02:00, because
  /// Monday was a working day.
  bool isOpenAt(DateTime now) {
    final today = now.weekday;
    final yesterday = now.subtract(const Duration(days: 1)).weekday;
    final nowMinutes = now.hour * 60 + now.minute;
    if (isAllDay) return days.contains(today);
    if (endMinutes > startMinutes) {
      return days.contains(today) &&
          nowMinutes >= startMinutes &&
          nowMinutes < endMinutes;
    }
    // Overnight: open from today's start into tomorrow, or from
    // yesterday's start into today.
    if (days.contains(today) && nowMinutes >= startMinutes) return true;
    if (days.contains(yesterday) && nowMinutes < endMinutes) return true;
    return false;
  }

  /// The next instant after [now] when the open/closed state
  /// flips (next open or next close), or null when there is no
  /// working day in the next 8 days (empty [days]). Used to tell
  /// the user when the office opens again, and to schedule the
  /// auto-activate / auto-close tick.
  DateTime? nextChangeAt(DateTime now) {
    if (days.isEmpty) return null;
    // Candidate transitions: each day's start and end instants
    // for today + the next 8 days. The first one after `now`
    // where the state actually flips is the answer.
    for (var offset = 0; offset <= 8; offset++) {
      final day = DateTime(now.year, now.month, now.day)
          .add(Duration(days: offset));
      for (final minutes in <int>[startMinutes, endMinutes]) {
        final at = day.add(Duration(minutes: minutes));
        if (!at.isAfter(now)) continue;
        if (isOpenAt(at) != isOpenAt(now)) return at;
        // A transition instant that does not flip the state
        // (e.g. the end of a window that never opened because
        // the day is not a working day) is skipped.
      }
    }
    return null;
  }

  /// The next instant after [now] when the office OPENS, or null
  /// when it is open now (already open) or never opens in the
  /// next 8 days. When closed, this is what "opens again" shows.
  DateTime? nextOpenAt(DateTime now) {
    if (isOpenAt(now)) return null;
    var at = nextChangeAt(now);
    // nextChangeAt may land on a close (an overnight window that
    // started yesterday closes after midnight — the next flip is
    // the close, not an open). Step forward until the state is open.
    var guard = 0;
    while (at != null && !isOpenAt(at) && guard < 20) {
      at = nextChangeAt(at);
      guard++;
    }
    return at;
  }

  /// "09:00–17:00" (24-hour clock, both locales).
  String formatRange() => '${_hhmm(startMinutes)}–${_hhmm(endMinutes)}';

  static String _hhmm(int minutes) {
    final h = (minutes ~/ 60).toString().padLeft(2, '0');
    final m = (minutes % 60).toString().padLeft(2, '0');
    return '$h:$m';
  }

  /// Working days as a short label. [shortNames] are the
  /// locale's day abbreviations indexed by weekday - 1
  /// (Mon..Sun), supplied by the UI so this file stays
  /// locale-free. "Mon–Fri" for a contiguous run, "Every day"
  /// is handled by the caller (this returns the joined list).
  String formatDays(List<String> shortNames) {
    if (days.isEmpty) return '';
    final sorted = days.toList()..sort();
    if (sorted.length == 7) {
      return shortNames.join(', ');
    }
    var isRun = sorted.length > 1;
    for (var i = 1; i < sorted.length; i++) {
      if (sorted[i] != sorted[i - 1] + 1) isRun = false;
    }
    if (isRun) {
      return '${shortNames[sorted.first - 1]}–${shortNames[sorted.last - 1]}';
    }
    return sorted.map((d) => shortNames[d - 1]).join(', ');
  }

  /// Parse from the RTDB `info/office` map. Null when the map is
  /// missing or has no usable hours (not an office circle).
  /// Out-of-range values are clamped, never thrown on.
  static OfficeHoursConfig? fromMap(Map? map) {
    if (map == null) return null;
    final start = map['startMinutes'];
    final end = map['endMinutes'];
    if (start is! int || end is! int) return null;
    final rawDays = map['days'];
    final days = <int>{};
    if (rawDays is List) {
      for (final d in rawDays) {
        final v = d is int ? d : int.tryParse('$d');
        if (v != null && v >= 1 && v <= 7) days.add(v);
      }
    } else if (rawDays is Map) {
      for (final e in rawDays.entries) {
        final v = int.tryParse('${e.key}');
        if (v != null && v >= 1 && v <= 7 && e.value == true) days.add(v);
      }
    }
    if (days.isEmpty) return null;
    final version = map['version'];
    return OfficeHoursConfig(
      startMinutes: start.clamp(0, 1439),
      endMinutes: end.clamp(0, 1439),
      days: days,
      version: version is int ? version : 0,
    );
  }

  Map<String, dynamic> toMap() => {
        'startMinutes': startMinutes,
        'endMinutes': endMinutes,
        'days': days.toList()..sort(),
        'version': version,
      };

  @override
  bool operator ==(Object other) =>
      other is OfficeHoursConfig &&
      other.startMinutes == startMinutes &&
      other.endMinutes == endMinutes &&
      other.days.length == days.length &&
      other.days.containsAll(days) &&
      other.version == version;

  @override
  int get hashCode =>
      Object.hash(startMinutes, endMinutes, days.length, version);
}

/// One worker's consent to office monitoring, as stored on their
/// OWN member node as `officeConsent: {status, version}`.
class OfficeConsent {
  const OfficeConsent({required this.status, required this.version});

  /// 'accepted' | 'declined'.
  final String status;

  /// The [OfficeHoursConfig.version] these consent applies to.
  final int version;

  /// True when this consent is a live acceptance of [config] —
  /// accepted AND bound to the current hours version. Anything
  /// else (declined, stale version, missing) is NOT consent.
  bool isCurrentAcceptanceFor(OfficeHoursConfig config) =>
      status == 'accepted' && version == config.version;

  static OfficeConsent? fromMap(Map? map) {
    if (map == null) return null;
    final status = map['status'];
    final version = map['version'];
    if (status is! String || version is! int) return null;
    if (status != 'accepted' && status != 'declined') return null;
    return OfficeConsent(status: status, version: version);
  }

  Map<String, dynamic> toMap() => {'status': status, 'version': version};
}

/// A worker's consent state for one office config, for the UI.
enum OfficeConsentStatus { pending, accepted, declined }

/// Resolve the consent state: pending when there is no consent,
/// when it is bound to an older hours version (the head changed
/// the hours — the worker must agree again), or when the status
/// is unknown; otherwise accepted / declined.
OfficeConsentStatus consentStatusFor({
  required OfficeConsent? consent,
  required OfficeHoursConfig config,
}) {
  if (consent == null) return OfficeConsentStatus.pending;
  if (consent.version != config.version) {
    return OfficeConsentStatus.pending;
  }
  return switch (consent.status) {
    'accepted' => OfficeConsentStatus.accepted,
    'declined' => OfficeConsentStatus.declined,
    _ => OfficeConsentStatus.pending,
  };
}

/// True when this member may be monitored right now: the circle
/// is an office circle, the hours are open now, and the member
/// accepted the CURRENT hours. Everything else (family circle,
/// closed hours, pending/declined/stale consent) is NOT monitored.
bool shouldMonitorMember({
  required OfficeHoursConfig? config,
  required OfficeConsent? consent,
  required DateTime now,
}) {
  if (config == null) return false;
  if (!config.isOpenAt(now)) return false;
  return consent?.isCurrentAcceptanceFor(config) ?? false;
}

/// True when location upload for this member must PAUSE — the
/// background-task form of the same check, from raw RTDB maps
/// (the task isolate reads the nodes directly). Paused when the
/// circle is an office circle AND (the hours are closed now OR
/// the member has not accepted the current hours). A family
/// circle (no office map) is never paused by this.
bool isOfficePausedNow({
  required Map? officeMap,
  required Map? consentMap,
  required DateTime now,
}) {
  final config = OfficeHoursConfig.fromMap(officeMap);
  if (config == null) return false;
  if (!config.isOpenAt(now)) return true;
  final consent = OfficeConsent.fromMap(consentMap);
  return !(consent?.isCurrentAcceptanceFor(config) ?? false);
}

/// Next-open info for the "opens again" message: the instant,
/// and whether it is today / tomorrow — both computed from the
/// SAME reference `now` passed to [nextOpenInfo], never from the
/// real clock inside this class (that made the flags untestable
/// and wrong whenever the caller passed a different `now`).
class NextOpenInfo {
  const NextOpenInfo({
    required this.at,
    required this.isToday,
    required this.isTomorrow,
  });

  final DateTime at;
  final bool isToday;

  /// True when the office opens tomorrow (the common closed
  /// overnight case) — the UI says "tomorrow at HH:MM".
  final bool isTomorrow;
}

/// The next opening after [now] for [config], or null when the
/// office is open now or never opens in the next 8 days.
NextOpenInfo? nextOpenInfo(OfficeHoursConfig config, DateTime now) {
  final at = config.nextOpenAt(now);
  if (at == null) return null;
  final today = DateTime(now.year, now.month, now.day);
  final tomorrow = today.add(const Duration(days: 1));
  final openDay = DateTime(at.year, at.month, at.day);
  return NextOpenInfo(
    at: at,
    isToday: openDay == today,
    isTomorrow: openDay == tomorrow,
  );
}
