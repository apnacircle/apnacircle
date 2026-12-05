import '../core/activation_code.dart';

/// A family circle (v0.3, 22 Nov 2026).
///
/// One person can be a MEMBER in one circle and ADMIN (parent) of
/// other circles — the role is PER CIRCLE, not per account. A circle
/// is created by a parent, who shares a 6-digit invite code; the
/// child joins with that code. Each circle has its own members,
/// PIN hash (so a parent who loses their phone recovers the PIN by
/// signing in on a new phone), locks and alerts.
///
/// Storage: Firebase Realtime Database (see SyncService). All of
/// this is plain data — no Firebase import here, so it stays
/// unit-testable without a Firebase project.
class CircleInfo {
  final String id;
  final String name;
  final String role; // 'parent' | 'child' | 'elderly' | 'member'
  final String inviteCode; // 6 digits, e.g. '482913'
  final DateTime? createdAt;

  /// Paid plan on this circle, or null = no plan (free, cap 10).
  /// Parsed from `circles/{id}/info/plan` by SyncService
  /// (v0.6.39 — activation codes). An expired plan is still
  /// stored here; the CAP falls back to 10, members stay.
  final CirclePlan? plan;

  const CircleInfo({
    required this.id,
    required this.name,
    this.role = 'parent',
    this.inviteCode = '',
    this.createdAt,
    this.plan,
  });

  bool get isAdmin => role == 'parent';

  CircleInfo copyWith({
    String? name,
    String? role,
    String? inviteCode,
    // A null plan means "keep the existing one" — plans are only
    // ever SET (redemption), never cleared, so this is enough.
    CirclePlan? plan,
  }) =>
      CircleInfo(
        id: id,
        name: name ?? this.name,
        role: role ?? this.role,
        inviteCode: inviteCode ?? this.inviteCode,
        createdAt: createdAt,
        plan: plan ?? this.plan,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'role': role,
        'inviteCode': inviteCode,
        'createdAt': createdAt?.toIso8601String(),
        if (plan != null) 'plan': plan!.toMap(),
      };

  factory CircleInfo.fromJson(Map<String, dynamic> j) => CircleInfo(
        id: j['id'] as String,
        name: j['name'] as String? ?? 'Family',
        role: j['role'] as String? ?? 'member',
        inviteCode: j['inviteCode'] as String? ?? '',
        createdAt: j['createdAt'] == null
            ? null
            : DateTime.parse(j['createdAt'] as String),
        plan: CirclePlan.tryFromMap(j['plan']),
      );
}

/// Which circle should be active after the list loads (v0.6.28,
/// pure): keep the current one when it is still in the list,
/// otherwise take the first circle, or null when there are no
/// circles at all. Before this, a fresh install left NO circle
/// active (the refresh only replaced a STALE id, never a null
/// one), so the app ran with activeCircle == null — the admin
/// wipe in Home never ran and every `?? false` admin check
/// treated the parent as a child, which re-locked the parent's
/// own apps (reported 27 Nov 2026, after installing v0.6.27).
String? resolveActiveCircleId({
  required String? currentActiveId,
  required List<String> circleIds,
}) {
  if (currentActiveId != null && circleIds.contains(currentActiveId)) {
    return currentActiveId;
  }
  return circleIds.isEmpty ? null : circleIds.first;
}

/// A circle event pushed to the parent (SOS, battery-low, phone-off).
/// Written to `circles/{id}/events/` in RTDB; the parent's phone
/// listens to that node. FCM push for the same events needs a server
/// / Cloud Function (see NotificationService) — RTDB events are the
/// in-app delivery channel that works with no server at all.
///
/// v0.6.41: [id] is the RTDB push key of the stored event — it is
/// NOT part of the stored value, so it is never in [toJson]; it is
/// passed separately by the reader (SyncService.subscribeEvents)
/// so the receiver can dedupe replays (the `onChildAdded`
/// listener replays every stored event on every reconnect, and
/// events are never deleted). An event built locally (SOS send,
/// tests) has id '' until it is read back from RTDB.
class CircleEvent {
  /// RTDB push key of this event ('' when built locally, not read
  /// from RTDB). Used only for dedupe — never written to RTDB.
  final String id;
  final String type; // 'sos' | 'lowBattery' | 'phoneOff' | 'internetOff' | 'locationOff'
  final String fromUid;
  final String fromName;
  final DateTime at;
  final double? lat;
  final double? lon;

  const CircleEvent({
    this.id = '',
    required this.type,
    required this.fromUid,
    required this.fromName,
    required this.at,
    this.lat,
    this.lon,
  });

  Map<String, dynamic> toJson() => {
        'type': type,
        'fromUid': fromUid,
        'fromName': fromName,
        'at': at.toIso8601String(),
        'lat': lat,
        'lon': lon,
      };

  factory CircleEvent.fromJson(Map<String, dynamic> j, {String id = ''}) =>
      CircleEvent(
        id: id,
        type: j['type'] as String,
        fromUid: j['fromUid'] as String? ?? '',
        fromName: j['fromName'] as String? ?? '',
        at: j['at'] == null
            ? DateTime.now()
            : DateTime.parse(j['at'] as String),
        lat: (j['lat'] as num?)?.toDouble(),
        lon: (j['lon'] as num?)?.toDouble(),
      );
}
