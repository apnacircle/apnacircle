import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/activation_code.dart';
import '../core/alerts.dart';
import '../core/call_member_cache.dart';
import '../core/location_service.dart';
import '../core/member_phone.dart';
import '../core/removal_detection.dart';
import '../core/remove_member.dart';
import '../l10n/strings.dart';
import '../models/chat_message.dart';
import '../models/circle.dart';
import '../models/member.dart';
import 'background_location_service.dart';
import 'billing_service.dart';
import 'device_owner_service.dart';
import 'sync_service.dart';

/// Family circle state: members (MAX 10), alerts, places.
///
/// TWO storage modes (v0.3, 22 Nov 2026):
/// * DEMO mode (no Firebase project / nobody signed in): everything
///   is local SharedPreferences, exactly like v0.2. The demo family
///   is seeded on first run.
/// * SYNCED mode (Firebase configured + signed in + an active
///   circle): the Realtime Database is the source of truth for the
///   member list. Local writes are ALSO pushed to RTDB, so a parent
///   changing a lock/alert on the parent phone updates the child's
///   phone live. The public API of this class is unchanged — the
///   screens do not need rewriting.
///
/// Multi-circle: [activeCircleId] comes from SyncService. A user
/// can be a member of one circle and admin of others; the role is
/// per circle (see CircleInfo / SyncService).
class FamilyService extends ChangeNotifier {
  static const _membersKey = 'family_members_v1';

  /// Alert changes whose RTDB publish has not been confirmed yet
  /// (v0.6.9): memberId -> newest local alert map. Kept in memory
  /// AND in SharedPreferences, so an app restart does not lose the
  /// fact that the server never got the change. A stale server
  /// value must never overwrite one of these (see _subscribeRemote).
  static const _pendingAlertsKey = 'family_pending_alerts_v1';
  final Map<String, Map<AlertType, bool>> _pendingAlerts = {};

  final List<Member> _members = [];
  List<Member> get members => List.unmodifiable(_members);
  int get memberCount => _members.length;

  /// Member cap for the ACTIVE circle (v0.6.39): the paid tier's
  /// cap while its plan is live, otherwise the free cap (10).
  /// Demo mode (no sync / no active circle) is always 10.
  ///
  /// v0.6.43: a tier bought through Google Play (see
  /// BillingService.playTierForCircle) ALSO raises the cap — the
  /// higher of the RTDB plan cap and the local Play grant wins.
  /// The grant is local to the buying phone (same honesty limit
  /// as the family flag); the cap that matters — join approval —
  /// runs on the head's phone, which is where the purchase was
  /// made. A Play grant never LOWERS the cap.
  int get memberCap {
    final plan = _sync?.activeCircle?.plan;
    final cap = effectiveMemberCap(plan);
    final playTier = _billing?.playTierForCircle(_sync?.activeCircleId);
    if (playTier == null) return cap;
    final playCap = tierMemberCap(playTier);
    return playCap > cap ? playCap : cap;
  }

  bool get isFull => _members.length >= memberCap;

  Member? get me => _members.isEmpty ? null : _members.first;

  /// My own member entry: by Firebase uid when synced, else the
  /// first (local demo) member.
  Member? get myMember {
    final sync = _sync;
    if (sync != null && sync.isAvailable && sync.uid != null) {
      for (final m in _members) {
        if (m.id == sync.uid) return m;
      }
      return null;
    }
    return me;
  }

  /// True when this phone is the circle parent (v0.6.16). Synced
  /// mode: the circle role from the server (cached locally — works
  /// offline). Demo mode (no circle selected): my own member
  /// entry — the seeded demo family has the local user as parent.
  /// The PIN gate in the UI is the real protection: a child
  /// holding the parent's phone still needs the code.
  bool get amParent {
    final sync = _sync;
    if (sync != null && sync.activeCircleId != null) {
      return sync.activeCircle?.isAdmin ?? false;
    }
    return myMember?.isParent ?? false;
  }

  /// My own id for self-checks (v0.6.16): the Firebase uid when
  /// synced, else my local member entry (demo mode).
  String? get myId {
    final sync = _sync;
    if (sync != null && sync.uid != null) return sync.uid;
    return myMember?.id;
  }

  /// Parent phone numbers in the active circle (for the offline
  /// SMS fallback — SMS goes ONLY to these numbers).
  List<String> get parentPhones => _members
      .where((m) => m.isParent && m.phone.isNotEmpty)
      .map((m) => m.phone)
      .toList();

  // --- Sync wiring ---

  SyncService? _sync;

  /// True when live sync is active: Firebase configured, signed
  /// in, and an active circle is selected.
  bool get isSynced =>
      _sync != null && _sync!.isAvailable && _sync!.activeCircleId != null;

  String? get activeCircleId => _sync?.activeCircleId;

  final _eventsController = StreamController<CircleEvent>.broadcast();

  /// SOS / battery / phone-off events arriving from the circle
  /// (other members' phones). The Home screen listens and shows
  /// them as an alert.
  Stream<CircleEvent> get circleEvents => _eventsController.stream;

  /// Test-only: push one circle event into [circleEvents] (the
  /// production path is SyncService.subscribeEvents over RTDB,
  /// which has no Firebase in widget tests). Used by
  /// v0641_sos_bell_test.dart to drive the SOS SnackBar.
  @visibleForTesting
  void emitTestEvent(CircleEvent event) {
    _eventsController.add(event);
  }

  /// adminDisabled events already delivered, keyed
  /// "<fromUid>|<ISO time>" (v0.6.13 dedupe — see the subscribe
  /// callback). Unbounded growth is not a concern: one entry per
  /// real deactivation, and the set lives only for the session.
  final Set<String> _seenAdminDisabled = {};

  final _chatController = StreamController<ChatMessage>.broadcast();

  /// New family chat messages from OTHER members (v0.6.11). The
  /// Home screen listens and rings a chat notification for each.
  /// My own messages are filtered here — I already know I sent
  /// them (same pattern as [circleEvents] above).
  Stream<ChatMessage> get newChatMessages => _chatController.stream;

  /// Chat baseline (v0.6.11): the first live page is HISTORY, not
  /// new messages — ringing for all 50 of them on every reconnect
  /// would be absurd. The first callback only records the ids;
  /// later callbacks emit only messages never seen before.
  bool _chatBaselineDone = false;
  Set<String> _seenChatIds = {};

  bool _subscribed = false;

  /// Notice shown when THIS phone was removed from its circle
  /// (v0.6.27): the parent removed me, so my account in that
  /// circle is closed — no more location sharing, no more alerts
  /// from me, and I only come back if I join again with the
  /// invite code. The Account & Circles screen shows it once;
  /// dismissing clears it. Null when nothing happened.
  String? removedNotice;

  /// Dismiss the removal notice (Account & Circles screen).
  void clearRemovedNotice() {
    removedNotice = null;
    notifyListeners();
  }

  void attachSync(SyncService sync) {
    _sync = sync;
  }

  BillingService? _billing;

  /// Play Billing wiring (v0.6.43): a tier bought through Google
  /// Play raises this phone's member cap (see [memberCap]).
  /// Optional — without it the cap comes from the RTDB plan only,
  /// exactly as before.
  void attachBilling(BillingService billing) {
    _billing = billing;
  }

  /// Add a member. Returns false (and adds nobody) when the circle
  /// is already full for its plan (free 10, silver 10, gold 20,
  /// platinum 40 — see [memberCap]) — enforced here IN THE APP
  /// ONLY: RTDB rules have no numChildren method, so no rule can
  /// count members (see database.rules.json). In synced mode the
  /// member node is also written to RTDB.
  bool addMember(Member member) {
    if (isFull) return false;
    if (_members.any((m) => m.phone == member.phone)) return false;
    _members.add(member);
    _save();
    _pushMemberNode(member);
    notifyListeners();
    return true;
  }

  /// Parent removes a member from the circle (v0.6.16 — the user
  /// asked for the option on 25 Nov 2026). Parent-only, never
  /// yourself, and removing someone already gone is a no-op with
  /// a plain message. Returns (ok, error): the error is plain
  /// words for the SnackBar. The member's `users/{uid}/circles`
  /// role entry is left alone, so they can re-join with the
  /// invite code (see SyncService.removeMemberNode).
  ///
  /// REMOVAL STICKS (rules v5, v0.6.27 — 27 Nov 2026): the old
  /// v2 rules let anyone write their own member node, so a
  /// removed member's phone re-created its node on its next
  /// blind location publish and the member came back within a
  /// minute, alerts and all. Under v5 a node CREATE needs a
  /// valid invite code (or a full node), and an UPDATE needs
  /// current membership — a blind publish satisfies neither.
  /// The removed phone also notices (its members read is
  /// denied) and stops sharing by itself; the parent's alerts
  /// centre hides the removed member's old events.
  Future<(bool, String?)> removeMember(
    String id, {
    bool isUrdu = false,
  }) async {
    if (!canRemoveMember(
      isAdmin: amParent,
      myUid: myId,
      targetMemberId: id,
    )) {
      // canRemoveMember is false for exactly two reasons: not
      // the parent, or the target is me (myId is never null when
      // amParent is true — the parent always has an entry).
      return (
        false,
        amParent
            ? tr(isUrdu, 'svc_memberCannotRemoveSelf')
            : tr(isUrdu, 'svc_memberOnlyParentRemove'),
      );
    }
    final target = _members.where((m) => m.id == id).firstOrNull;
    if (target == null) {
      return (false, tr(isUrdu, 'svc_memberAlreadyGone'));
    }
    _members.remove(target);
    _save();
    await _removeMemberNode(id);
    notifyListeners();
    return (true, null);
  }

  /// Parent sets a member's SIM number AFTER joining (v0.6.14 —
  /// the change-later option for members who joined before numbers
  /// were asked at join time, e.g. mehvish). Parent-only (admin)
  /// and never for their own number — enforced here AND in the UI,
  /// which also asks for the parent PIN first. Returns (ok, error):
  /// the error is plain words for the SnackBar. The server write
  /// happens BEFORE the local update, so a failed publish can never
  /// leave a local number that the next remote sync reverts (the
  /// v0.6.9 toggle-revert lesson). In demo mode there is no server
  /// and the local update is the whole change.
  Future<(bool, String?)> setMemberPhone(
    String memberId,
    String rawInput, {
    bool isUrdu = false,
  }) async {
    final validated = validateMemberPhone(rawInput, isUrdu: isUrdu);
    final normalized = validated.number;
    if (normalized == null) return (false, validated.error);
    if (!canSetMemberPhone(
      isAdmin: _sync?.activeCircle?.isAdmin ?? false,
      myUid: _sync?.uid,
      targetMemberId: memberId,
    )) {
      return (false, tr(isUrdu, 'svc_memberOnlyParentSetNumber'));
    }
    final i = _members.indexWhere((m) => m.id == memberId);
    if (i < 0) return (false, tr(isUrdu, 'svc_memberNotFound'));
    if (isSynced && activeCircleId != null) {
      final ok = await _sync!.setMemberPhone(
        activeCircleId!,
        memberId,
        normalized,
      );
      if (!ok) {
        return (
          false,
          tr(isUrdu, 'svc_memberSaveNumberFailed'),
        );
      }
    }
    _members[i] = _members[i].copyWith(phone: normalized);
    await _save();
    notifyListeners();
    return (true, null);
  }

  /// Update one member's live location (called by LocationService).
  /// In synced mode only MY OWN location is published (other
  /// members' locations arrive from RTDB).
  void updateLocation(String id, double lat, double lon, DateTime at) {
    final i = _members.indexWhere((m) => m.id == id);
    if (i < 0) return;
    _members[i] =
        _members[i].copyWith(lat: lat, lon: lon, lastSeen: at, isOnline: true);
    _save();
    if (isSynced && _sync!.uid == id) {
      unawaited(_sync!.publishMyLocation(activeCircleId!, _members[i]));
    }
    notifyListeners();
  }

  /// Publish MY live location (GPS fix + battery) to the active
  /// circle. Creates my member node first if it does not exist
  /// yet (fresh circle). No-op in demo mode.
  Future<void> publishSelfLocation(
    double lat,
    double lon,
    int battery,
  ) async {
    if (!isSynced) return;
    final circleId = activeCircleId!;
    final uid = _sync!.uid!;
    await _sync!.ensureMyMemberNode(circleId);
    var mine = myMember;
    if (mine == null) {
      mine = Member(
        id: uid,
        name: 'Me',
        phone: '',
        role: _sync!.activeCircle?.role ?? 'member',
        lastSeen: DateTime.now(),
        isOnline: true,
      );
      _members.add(mine);
    }
    // v0.6.13: the uninstall-protection level rides on my member
    // node so the parent sees it. Read fresh here (main isolate —
    // the platform channel is available); unknown leaves the
    // server value alone.
    final level = await DeviceOwnerService().currentLevel();
    final i0 = _members.indexWhere((m) => m.id == uid);
    if (i0 >= 0) {
      _members[i0] = _members[i0].copyWith(protection: level);
    }
    updateLocation(uid, lat, lon, DateTime.now());
    // Battery rides on the same node — stamped with when it was
    // read, so viewers can tell a live level from a stale one
    // (v0.6.6).
    final now = DateTime.now();
    final i = _members.indexWhere((m) => m.id == uid);
    if (i >= 0) {
      _members[i] =
          _members[i].copyWith(battery: battery, batteryAt: now);
      _save();
      unawaited(_sync!.publishMyLocation(circleId, _members[i]));
      notifyListeners();
    }
  }

  /// Publish ONLY my battery (v0.6.6): the level changed (or 15
  /// minutes passed) while I have not moved, so there is no new
  /// location to send. Unknown levels never publish — there is
  /// nothing new to share, and -1 must never overwrite a real
  /// level (v0.6.2). No-op in demo mode.
  Future<void> publishSelfBattery(int battery) async {
    if (!isSynced) return;
    if (battery < 0 || battery > 100) return;
    final circleId = activeCircleId!;
    final uid = _sync!.uid!;
    final i = _members.indexWhere((m) => m.id == uid);
    if (i < 0) return;
    final now = DateTime.now();
    _members[i] = _members[i].copyWith(battery: battery, batteryAt: now);
    _save();
    unawaited(_sync!.publishBattery(
      circleId: circleId,
      uid: uid,
      battery: battery,
      at: now,
      protection: _members[i].protection,
    ));
    notifyListeners();
  }

  /// Change one alert for one member. The caller (UI) must already
  /// have verified the parent PIN — see AlertsScreen — EXCEPT for
  /// a member changing their OWN alerts (v0.6.35: no PIN needed).
  /// In synced mode the change is pushed to RTDB, so the member's
  /// phone gets it live.
  ///
  /// v0.6.35 — a member owns their own alerts: a change to a
  /// MEMBER's alerts is accepted only from that member's own
  /// phone (memberId == my id). A parent-driven change to a
  /// member's alerts is REFUSED here, so it never lands locally
  /// and is never published — defense in depth, since the UI
  /// never offers it either. A child's alerts stay
  /// parent-controlled: the PIN gate in AlertsScreen is the
  /// control, so child targets are still accepted here.
  ///
  /// v0.6.9 — the toggle used to flip back OFF by itself: the
  /// publish was fire-and-forget, and the members refresh (below)
  /// wiped the local ON before the server value arrived. Now the
  /// newest local intent is kept as pending until its publish is
  /// confirmed, and a stale server value can never clobber it.
  void setAlert(String memberId, AlertType type, bool value) {
    final i = _members.indexWhere((m) => m.id == memberId);
    if (i < 0) return;
    // v0.6.35: refuse a parent-driven change to a member's
    // alerts — only the member themself, on their own phone,
    // may change them. A refused write never lands locally and
    // is never published.
    final target = _members[i];
    if (target.role == 'member') {
      final selfId = myId;
      if (selfId == null || selfId != memberId) return;
    }
    // v0.6.34 QA: start from the defaults, not from the stored
    // map — a fresh member's map is empty, so toggling ONE alert
    // used to publish a partial map ({sos: true}) and silently
    // turn every other default-ON alert OFF on the server.
    final alerts = {
      ...defaultAlertSettings(),
      ..._members[i].alerts,
      type: value,
    };
    _members[i] = _members[i].copyWith(alerts: alerts);
    _save();
    if (isSynced) {
      _pendingAlerts[memberId] = alerts;
      unawaited(_savePendingAlerts());
      unawaited(_publishAlertsAndTrack(memberId, alerts));
    }
    notifyListeners();
  }

  /// Publish one member's alerts and clear the pending record only
  /// when THIS publish landed. A newer setAlert meanwhile replaces
  /// the pending entry, so an old completion never clears a newer
  /// intent (compared by identity: each setAlert builds a new map).
  Future<void> _publishAlertsAndTrack(
    String memberId,
    Map<AlertType, bool> alerts,
  ) async {
    final ok =
        await _sync!.publishAlerts(activeCircleId!, memberId, alerts);
    if (ok && identical(_pendingAlerts[memberId], alerts)) {
      _pendingAlerts.remove(memberId);
      unawaited(_savePendingAlerts());
    }
  }

  /// Re-publish any alert change whose publish never landed (phone
  /// was offline, app restarted). Called whenever a members event
  /// proves we are online again, and after load(). Safe to call
  /// any time: with nothing pending it is a no-op.
  Future<void> retryPendingAlertPublishes() async {
    if (!isSynced || _pendingAlerts.isEmpty) return;
    final pending = Map<String, Map<AlertType, bool>>.of(_pendingAlerts);
    for (final entry in pending.entries) {
      final ok = await _sync!
          .publishAlerts(activeCircleId!, entry.key, entry.value);
      if (ok && identical(_pendingAlerts[entry.key], entry.value)) {
        _pendingAlerts.remove(entry.key);
      }
    }
    unawaited(_savePendingAlerts());
  }

  /// Persist the pending-alerts record so an app restart does not
  /// lose the fact that the server never got a change (v0.6.9).
  /// Written on every pending change; removed when nothing is
  /// pending. A corrupt record is dropped, never trusted.
  Future<void> _savePendingAlerts() async {
    final prefs = await SharedPreferences.getInstance();
    if (_pendingAlerts.isEmpty) {
      await prefs.remove(_pendingAlertsKey);
      return;
    }
    await prefs.setString(
      _pendingAlertsKey,
      jsonEncode({
        for (final e in _pendingAlerts.entries)
          e.key: {for (final a in e.value.entries) a.key.name: a.value},
      }),
    );
  }

  Future<void> _loadPendingAlerts() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingAlertsKey);
    if (raw == null) return;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      for (final e in map.entries) {
        final alerts = <AlertType, bool>{};
        for (final a in (e.value as Map).entries) {
          for (final t in AlertType.values) {
            if (t.name == a.key && a.value is bool) {
              alerts[t] = a.value as bool;
            }
          }
        }
        if (alerts.isNotEmpty) _pendingAlerts[e.key] = alerts;
      }
    } catch (_) {
      _pendingAlerts.clear();
    }
  }

  /// Apply a members snapshot from RTDB (v0.6.9).
  ///
  /// User-reported 24 Nov 2026: an alert switched ON kept turning
  /// itself OFF. Cause: the members node in RTDB never carries
  /// alert changes — [SyncService.publishMyLocation] writes
  /// lat/lon/battery only, and alerts live in the separate
  /// `alerts/{memberId}` node (see [SyncService.publishAlerts]) —
  /// so every members snapshot arrived with the join-time alerts
  /// and overwrote the toggle the parent had just set (then
  /// [_save] persisted the reverted value). The child's phone was
  /// offline ("no data"), so no round-trip ever refreshed the
  /// members node either.
  ///
  /// Fix: alerts are owned by the alerts node, never by the
  /// members snapshot — when a remote member already exists
  /// locally, its local alerts survive the merge. Everything else
  /// (location, battery, online) still comes from the snapshot.
  @visibleForTesting
  void applyRemoteMembers(List<Member> remote) {
    final merged = remote.map((m) {
      final i = _members.indexWhere((x) => x.id == m.id);
      if (i < 0) return m;
      return m.copyWith(alerts: Map.of(_members[i].alerts));
    }).toList();
    _members
      ..clear()
      ..addAll(merged);
    _save();
    notifyListeners();
  }

  /// Location Lock: a member CANNOT turn sharing off themselves.
  /// Only the parent (PIN verified) can change this, from the
  /// parent phone. Turning it off here only stops the UI toggle —
  /// native enforcement (Device Admin) is documented in README.
  void setLocationSharing(String memberId, bool on) {
    final i = _members.indexWhere((m) => m.id == memberId);
    if (i < 0) return;
    _members[i] = _members[i].copyWith(locationSharingOn: on);
    _save();
    if (isSynced && _sync!.uid == memberId) {
      unawaited(_sync!.publishMyLocation(activeCircleId!, _members[i]));
    }
    notifyListeners();
  }

  /// Apply a location that arrived by SMS while the member's phone
  /// was offline (parent side). The member stays OFFLINE (no data)
  /// and the location is labelled "SMS se aayi" with the SMS time
  /// (see [Member.locationViaSms]). Matched by phone number —
  /// the sender is a member of this circle.
  /// Returns false when the sender is not a member (never apply
  /// an SMS from a stranger).
  bool applySmsLocation(
    String fromPhone,
    double lat,
    double lon,
    DateTime at,
  ) {
    final member = memberByPhone(fromPhone);
    if (member == null) return false;
    final i = _members.indexWhere((m) => m.id == member.id);
    _members[i] = _members[i].copyWith(
      lat: lat,
      lon: lon,
      lastSeen: at,
      isOnline: false,
      locationViaSms: true,
    );
    _save();
    notifyListeners();
    return true;
  }

  Member? memberByPhone(String phone) {
    final norm = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    for (final m in _members) {
      if (m.phone.replaceAll(RegExp(r'[^0-9+]'), '') == norm) return m;
    }
    return null;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_membersKey);
    if (raw != null) {
      try {
        _members
          ..clear()
          ..addAll(
            (jsonDecode(raw) as List).map(
              (e) => Member.fromJson(e as Map<String, dynamic>),
            ),
          );
      } catch (_) {
        _members.clear();
      }
    }
    await _loadPendingAlerts();
    notifyListeners();
    _subscribeRemote();
  }

  /// Subscribe to the active circle's RTDB nodes (members + my
  /// alerts + circle events). In demo mode this does nothing.
  void _subscribeRemote() {
    if (!isSynced || _subscribed) return;
    _subscribed = true;
    final circleId = activeCircleId!;
    final sync = _sync!;
    sync.subscribeMembers(circleId, (remote) {
      applyRemoteMembers(remote);
      // A members event proves we are online again — retry any
      // alert publish that never landed while offline (v0.6.9).
      unawaited(retryPendingAlertPublishes());
    }, onError: handleMembersReadError);
    sync.subscribeAlerts(circleId, sync.uid!, (alerts) {
      final i = _members.indexWhere((m) => m.id == sync.uid);
      if (i < 0) return;
      // A local change that has not published yet is newer than
      // anything the server can send — never let a stale server
      // value clobber it (v0.6.9). Once the publish lands, the
      // pending record clears and server values apply again.
      if (_pendingAlerts.containsKey(sync.uid)) return;
      _members[i] = _members[i].copyWith(alerts: alerts);
      _save();
      notifyListeners();
    });
    sync.subscribeEvents(circleId, (event) {
      // Ignore my own events (I already know I pressed SOS).
      if (event.fromUid == sync.uid) return;
      // Dedupe adminDisabled (v0.6.13): the background task and
      // the next app start watch the same pending flag, so one
      // deactivation can arrive twice with the same timestamp —
      // the parent must see it once, not twice.
      if (event.type == 'adminDisabled' &&
          _seenAdminDisabled.contains(
            '${event.fromUid}|${event.at.toIso8601String()}',
          )) {
        return;
      }
      if (event.type == 'adminDisabled') {
        _seenAdminDisabled.add(
          '${event.fromUid}|${event.at.toIso8601String()}',
        );
      }
      _eventsController.add(event);
    });
    sync.subscribeChat(circleId, (remote) {
      // v0.6.11: new chat messages from other members. First
      // page = history (baseline only); later pages emit only
      // messages never seen before, so a reconnect never rings
      // for old messages.
      final ids = <String>{};
      for (final m in remote) {
        ids.add(m.id);
        if (_chatBaselineDone &&
            !_seenChatIds.contains(m.id) &&
            m.senderId != sync.uid) {
          _chatController.add(m);
        }
      }
      _seenChatIds = ids;
      _chatBaselineDone = true;
    });
  }

  /// The members subscription errored (v0.6.27). A removed
  /// member's read is DENIED by the circle-level read rule, so
  /// the stream dies with permission-denied instead of an empty
  /// list. That is the removal signal — but a transient auth
  /// glitch must never nuke the circle, so verify first with a
  /// one-time read of my own node: gone (or still denied) means
  /// removed; still there, or the check itself failed, means
  /// ignore the error and keep going.
  Future<void> handleMembersReadError(Object error) async {
    if (!isPermissionDeniedError(error)) return;
    final circleId = activeCircleId;
    if (circleId == null || _sync == null) return;
    final check = await _sync!.myMemberNodeCheck(circleId);
    if (shouldTreatAsRemoved(memberNodeExists: check)) {
      await handleRemovedFromCircle(circleId);
    }
  }

  /// I was removed from [circleId] (v0.6.27): stop sharing at
  /// once, drop the circle locally, and tell the user. The
  /// background location service is stopped so it can never
  /// re-create my node (rules v5 would deny the write anyway),
  /// and the account stays closed until I join again with the
  /// invite code. Guarded against double-runs (the members
  /// stream can error more than once while it dies).
  bool _removalHandling = false;
  Future<void> handleRemovedFromCircle(String circleId) async {
    if (_removalHandling) return;
    _removalHandling = true;
    try {
      await BackgroundLocationService.stop();
      _members.clear();
      _subscribed = false;
      await _save();
      await _sync?.removeCircleLocally(circleId);
      // No caller can thread the locale here (this runs from a
      // stream error) — read the persisted choice instead.
      final prefs = await SharedPreferences.getInstance();
      final isUrdu = prefs.getString('language_code_v1') == 'ur';
      removedNotice = tr(isUrdu, 'svc_removedNotice');
      notifyListeners();
    } finally {
      _removalHandling = false;
    }
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _membersKey,
      jsonEncode(_members.map((m) => m.toJson()).toList()),
    );
    // v0.6.5: keep the native SIM-call overlay cache fresh — the
    // native receiver reads it without the Flutter engine running,
    // so it must be rewritten on EVERY member change, not just on
    // location updates. Every mutation flows through _save().
    // v0.6.14: the cache's "my" position prefers this phone's
    // freshest real fix over a stale published entry — a Shared-
    // Preferences read per save, no GPS, no network.
    final lastKnown = await LocationService().lastKnown();
    await CallMemberCache.save(
      _members,
      myId: _sync?.uid,
      lastKnown: lastKnown,
    );
  }

  Future<void> _pushMemberNode(Member member) async {
    if (!isSynced) return;
    try {
      await _sync!.publishMyLocation(activeCircleId!, member);
    } catch (_) {
      // Local copy is already saved; RTDB retries on next change.
    }
  }

  Future<void> _removeMemberNode(String memberId) async {
    if (!isSynced) return;
    try {
      await _sync!.removeMemberNode(activeCircleId!, memberId);
    } catch (_) {
      // Local removal already happened.
    }
  }

  /// Demo family (Lahore) — used ONLY until real accounts exist.
  /// Remove before production: real members come from Firebase Auth.
  void seedDemoFamily() {
    if (_members.isNotEmpty) return;
    final defaults = defaultAlertSettings();
    _members.addAll([
      Member(
        id: 'me',
        name: 'Mujahid',
        phone: '+923001234567',
        role: 'parent',
        lat: 31.5204,
        lon: 74.3587,
        lastSeen: DateTime.now(),
        battery: 82,
        isOnline: true,
        alerts: Map.of(defaults),
      ),
      Member(
        id: 'ali',
        name: 'Ali',
        phone: '+923005550103',
        role: 'child',
        lat: 31.5497,
        lon: 74.3436,
        lastSeen: DateTime.now().subtract(const Duration(minutes: 5)),
        battery: 64,
        isOnline: true,
        alerts: Map.of(defaults),
      ),
      Member(
        id: 'ammi',
        name: 'Ammi',
        phone: '+923004440202',
        role: 'elderly',
        lat: 31.4687,
        lon: 74.3110,
        lastSeen: DateTime.now().subtract(const Duration(minutes: 22)),
        battery: 41,
        isOnline: false,
        alerts: Map.of(defaults),
      ),
    ]);
    notifyListeners();
  }

  @override
  void dispose() {
    _eventsController.close();
    _chatController.close();
    super.dispose();
  }
}
