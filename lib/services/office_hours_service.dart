import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/office_hours.dart';
import '../models/member.dart';
import 'family_service.dart';
import 'sync_service.dart';

/// Office hours state for the active circle (v0.6.37).
///
/// Owns the live `info/office` subscription for the active
/// circle, the per-minute open/closed tick, and the head/worker
/// writes (hours + consent). All enforcement reads go through
/// here — location upload (foreground loop + background task),
/// the head's Map, chat, calls and SOS ask this service whether
/// the office circle is open and whether a worker consented.
///
/// DESIGN (see lib/core/office_hours.dart for the storage +
/// rules notes):
/// * Hours live under `info/office` (creator-writable); consent
///   lives on each worker's own member node (self-writable).
/// * Consent is bound to the hours version: a hours change makes
///   every old consent stale (pending) until the worker agrees
///   again — the head never writes member nodes.
/// * The shutdown is PER OFFICE CIRCLE: a family circle has no
///   office config, so every check below answers "not an office
///   circle" and nothing is gated.
///
/// For tests, the RTDB stream and the minute ticker are
/// injectable, and [refresh] takes a fake `now` — the service
/// itself never touches the network in a unit test.
class OfficeHoursService extends ChangeNotifier {
  OfficeHoursService({
    required SyncService sync,
    required FamilyService family,
    Stream<Map<String, dynamic>?> Function(String circleId)? officeStream,
    Timer Function(Duration duration, void Function(Timer) callback)?
        createTimer,
  })  : _sync = sync,
        _family = family,
        _officeStream = officeStream ?? sync.officeConfigStream,
        _createTimer = createTimer ?? Timer.periodic {
    _sync.addListener(_onSyncChanged);
    _family.addListener(_onFamilyChanged);
    _subscribeToOffice();
    _ticker = _createTimer(const Duration(minutes: 1), (_) => refresh());
  }

  final SyncService _sync;
  final FamilyService _family;
  final Stream<Map<String, dynamic>?> Function(String circleId)
      _officeStream;
  final Timer Function(Duration duration, void Function(Timer) callback)
      _createTimer;

  StreamSubscription<Map<String, dynamic>?>? _officeSub;
  String? _subscribedCircleId;
  Timer? _ticker;

  OfficeHoursConfig? _config;
  OfficeHoursConfig? get config => _config;

  /// True when the active circle is an office circle (it has
  /// hours set). A family circle has no config — nothing is
  /// ever gated for it.
  bool get isOffice => _config != null;

  /// True when I am the head (admin/creator) of the active
  /// circle. Only the head sets the hours.
  bool get amHead => _sync.activeCircle?.role == 'parent';

  /// True when the office is open right now (local time).
  /// A family circle is never "closed" — this is false only
  /// for an office circle outside its hours.
  bool get isClosed => _config != null && !_config!.isOpenAt(DateTime.now());

  /// True when the office is open right now. Family circles
  /// always count as open (nothing gated).
  bool isOpen({DateTime? now}) =>
      _config == null || _config!.isOpenAt(now ?? DateTime.now());

  /// The next opening after now, for the "opens again" message.
  /// Null when open now (or a family circle).
  NextOpenInfo? nextOpen({DateTime? now}) {
    final c = _config;
    if (c == null) return null;
    return nextOpenInfo(c, now ?? DateTime.now());
  }

  /// My consent state for the current hours. The head has no
  /// consent to give (they set the hours) — this is 'accepted'
  /// for the head so the head is never gated as a worker.
  OfficeConsentStatus get myConsentStatus {
    if (_config == null) return OfficeConsentStatus.accepted;
    if (amHead) return OfficeConsentStatus.accepted;
    final mine = _family.myMember;
    return consentStatusFor(
      consent: _consentOf(mine),
      config: _config!,
    );
  }

  /// One member's consent state for the current hours (the head's
  /// list on the circle screen). The head themself reads as
  /// 'accepted' (they are the monitor, not the monitored).
  OfficeConsentStatus consentStatusOf(Member m) {
    final c = _config;
    if (c == null) return OfficeConsentStatus.accepted;
    if (m.isParent) return OfficeConsentStatus.accepted;
    return consentStatusFor(consent: _consentOf(m), config: c);
  }

  /// True when this member may be monitored right now (head's
  /// Map): office circle + hours open + the member accepted the
  /// CURRENT hours. The head themself is always "monitored"
  /// (their location shows on the shared map during open hours).
  bool shouldMonitor(Member m, {DateTime? now}) {
    final c = _config;
    if (c == null) return true;
    if (m.isParent) return true;
    return shouldMonitorMember(
      config: c,
      consent: _consentOf(m),
      now: now ?? DateTime.now(),
    );
  }

  /// True when MY phone may publish its location to the active
  /// circle right now. The foreground location loop and the
  /// background task both ask this (the task through the pure
  /// [isOfficePausedNow] check on the raw nodes). A family
  /// circle is always publishable. [now] is injectable for
  /// tests; the app always uses the real clock.
  bool shouldPublishMyLocation({DateTime? now}) {
    final c = _config;
    if (c == null) return true;
    if (amHead) return true;
    final at = now ?? DateTime.now();
    if (!c.isOpenAt(at)) return false;
    return _consentOf(_family.myMember)?.isCurrentAcceptanceFor(c) ??
        false;
  }

  /// Fired when the active office circle just CLOSED (the tick
  /// saw open → closed). Home wires this to end any active call
  /// in that circle and show "Office closed". Null = nobody
  /// wired it (tests / non-Home contexts).
  VoidCallback? onOfficeClosed;

  /// Fired when the active office circle just OPENED (the tick
  /// saw closed → open). Home wires this to refresh the UI.
  VoidCallback? onOfficeOpened;

  bool _wasOpen = true;

  /// Recompute open/closed for [now] (default: now). Notifies
  /// listeners — and fires [onOfficeClosed]/[onOfficeOpened] —
  /// only when the state actually flipped. Called by the minute
  /// ticker and by the circle/config listeners.
  void refresh({DateTime? now}) {
    final open = isOpen(now: now ?? DateTime.now());
    if (open == _wasOpen) return;
    _wasOpen = open;
    notifyListeners();
    if (open) {
      onOfficeOpened?.call();
    } else {
      onOfficeClosed?.call();
    }
  }

  /// Head sets (or changes) the office hours. Only the head may
  /// call this — workers get false. The new version is "now", so
  /// every worker's old consent goes stale (pending) until they
  /// agree to the new hours. Returns false when the write failed
  /// (offline / not the head).
  Future<bool> proposeHours({
    required int startMinutes,
    required int endMinutes,
    required Set<int> days,
  }) async {
    if (!amHead) return false;
    if (days.isEmpty) return false;
    final circleId = _sync.activeCircleId;
    if (circleId == null) return false;
    final config = OfficeHoursConfig(
      startMinutes: startMinutes.clamp(0, 1439),
      endMinutes: endMinutes.clamp(0, 1439),
      days: days,
      version: DateTime.now().millisecondsSinceEpoch,
    );
    return _sync.setOfficeHours(circleId, config);
  }

  /// A worker records their agreement to the CURRENT hours.
  /// Returns false when there are no hours to agree to, or the
  /// write failed (offline).
  Future<bool> respondConsent(String status) async {
    final c = _config;
    final circleId = _sync.activeCircleId;
    if (c == null || circleId == null) return false;
    if (status != 'accepted' && status != 'declined') return false;
    return _sync.setMyOfficeConsent(circleId, status, c.version);
  }

  /// A worker withdraws their agreement (same as declining the
  /// current hours). Monitoring of this worker stops at once.
  Future<bool> withdrawConsent() => respondConsent('declined');

  OfficeConsent? _consentOf(Member? m) {
    if (m == null) return null;
    if (m.officeConsentStatus == null) return null;
    return OfficeConsent(
      status: m.officeConsentStatus!,
      version: m.officeConsentVersion ?? 0,
    );
  }

  void _onSyncChanged() {
    _subscribeToOffice();
  }

  void _onFamilyChanged() {
    // Members (and my consent) changed — the consent list and
    // the Map visibility may have changed with them.
    notifyListeners();
  }

  void _subscribeToOffice() {
    final circleId = _sync.activeCircleId;
    if (circleId == _subscribedCircleId) return;
    unawaited(_officeSub?.cancel());
    _officeSub = null;
    _subscribedCircleId = circleId;
    _config = null;
    _wasOpen = true;
    if (circleId == null) {
      notifyListeners();
      return;
    }
    _officeSub = _officeStream(circleId).listen(
      (map) {
        _config = OfficeHoursConfig.fromMap(map);
        refresh();
        notifyListeners();
      },
      onError: (_) {
        // A failed subscription leaves the last known config —
        // never crash the app for an office-hours read.
      },
    );
  }

  @override
  void dispose() {
    _ticker?.cancel();
    unawaited(_officeSub?.cancel());
    _sync.removeListener(_onSyncChanged);
    _family.removeListener(_onFamilyChanged);
    super.dispose();
  }
}
