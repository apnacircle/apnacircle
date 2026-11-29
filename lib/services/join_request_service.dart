import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/join_request.dart';
import '../l10n/strings.dart';
import '../models/circle.dart';
import 'auth_service.dart';
import '../core/member_phone.dart';
import 'firebase_config.dart';
import 'pin_service.dart';
import 'sync_service.dart';

/// Join requests (v0.6.30): a child asks, the parent allows.
///
/// * CHILD: [submitRequest] writes one `pending` node under the
///   circle (invite code + name + phone + the HASH of the parent
///   PIN typed). [watchMyRequest] listens to that node — approved
///   means the child's phone may now run the normal join itself;
///   denied means "try again" (wrong parent code, or the parent
///   said no). A returning member skips the request and re-joins
///   directly (their role entry still exists).
/// * PARENT: [watchCircleRequests] live-listens to the active
///   circle's requests; [approve]/[deny] decide. [verifyPendingRequests]
///   auto-denies a request whose PIN hash does not match the
///   circle's real PIN, so the child gets a fast, clear answer
///   ("code ghalat tha") without the parent having to look.
/// * v0.6.34 (global overlay): [watchAdminCircles] live-listens to
///   EVERY circle this phone parents, and [allPendingRequests]
///   returns the pending requests across all of them, newest first
///   — so a request in a non-active circle surfaces too, wherever
///   the parent is in the app, not just on the Map tab.
/// * [refreshAllPending] counts pending requests across every
///   circle this phone parents, so a request in a non-active
///   circle is still visible on Home.
///
/// All methods are safe no-ops / clear errors when Firebase is
/// not configured or nobody is signed in — demo mode never
/// touches this class's Firebase code.
class JoinRequestService extends ChangeNotifier {
  JoinRequestService({
    required SyncService sync,
    required AuthService auth,
  })  : _sync = sync,
        _auth = auth;

  final SyncService _sync;
  final AuthService _auth;

  bool get isAvailable => _sync.isAvailable;

  DatabaseReference get _root => FirebaseDatabase.instanceFor(
        app: Firebase.app(),
        databaseURL: FirebaseConfig.databaseUrl,
      ).ref();

  // --- child side ---

  JoinRequest? _myRequest;
  JoinRequest? get myRequest => _myRequest;

  /// Circle of my still-open request, persisted so the waiting
  /// screen resumes after the app restarts.
  String? _pendingCircleId;
  String? get pendingCircleId => _pendingCircleId;

  StreamSubscription<DatabaseEvent>? _mySub;

  static const _pendingCircleKey = 'join_pending_circle_v1';

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _pendingCircleId = prefs.getString(_pendingCircleKey);
  }

  Future<void> _savePendingCircle(String? circleId) async {
    _pendingCircleId = circleId;
    final prefs = await SharedPreferences.getInstance();
    if (circleId == null) {
      await prefs.remove(_pendingCircleKey);
    } else {
      await prefs.setString(_pendingCircleKey, circleId);
    }
  }

  /// Submit a join request (child). Returns (request, error).
  /// When the request is null AND the error is null, the child
  /// already had a role in this circle and joined directly.
  Future<(JoinRequest?, String?)> submitRequest({
    required String inviteCode,
    required String phone,
    required String parentPin,
    required String displayName,
    bool isUrdu = false,
  }) async {
    if (!isAvailable || _auth.uid == null) {
      return (null, tr(isUrdu, 'svc_joinNeedSignIn'));
    }
    final code = inviteCode.trim();
    final name = displayName.trim();
    if (code.isEmpty) return (null, tr(isUrdu, 'svc_joinEnterInviteCode'));
    if (name.isEmpty) return (null, tr(isUrdu, 'svc_joinEnterName'));
    if (phone.trim().isEmpty) {
      return (null, tr(isUrdu, 'svc_joinEnterPhone'));
    }
    // v0.6.34 QA: the phone used to be stored as long as it was
    // non-empty — "abc" or "123" sailed through, the parent saw
    // garbage on the request, and SIM-call matching for that
    // member could never work. Validate the same way every other
    // phone entry is validated, and store the normalised number.
    final validated = validateMemberPhone(phone, isUrdu: isUrdu);
    if (validated.number == null) {
      return (null, validated.error);
    }
    final cleanPhone = validated.number!;
    if (parentPin.trim().length < 4) {
      return (null, tr(isUrdu, 'svc_joinPinMinDigits'));
    }
    try {
      // Resolve the code -> circle (invites read is open to any
      // signed-in user — the code IS the credential).
      final inviteSnap =
          await _root.child(FirebaseConfig.invitePath(code)).get();
      if (!inviteSnap.exists || inviteSnap.value == null) {
        return (null, tr(isUrdu, 'svc_joinNoCircleForCode'));
      }
      final circleId = inviteSnap.value as String;
      // Returning member? Their role entry still exists — re-join
      // directly, no request, no parent approval needed again.
      final roleSnap = await _root
          .child(FirebaseConfig.userCircleRolePath(_auth.uid!, circleId))
          .get();
      if (roleSnap.exists && roleSnap.value != null) {
        final (circle, err) = await _sync.joinCircle(
          code,
          phoneNumber: cleanPhone,
          role: 'child',
          displayName: name,
          isUrdu: isUrdu,
        );
        if (circle == null) {
          return (null, err ?? tr(isUrdu, 'svc_joinFailed'));
        }
        await _savePendingCircle(null);
        return (null, null);
      }
      final req = JoinRequest(
        circleId: circleId,
        uid: _auth.uid!,
        name: name,
        phone: cleanPhone,
        inviteCode: code,
        pinHashAttempt: PinService.hashPin(parentPin.trim()),
        requestedAtMs: DateTime.now().millisecondsSinceEpoch,
        status: JoinRequestStatus.pending,
        // v0.6.35: the proposed role — request-path joiners are
        // children by onboarding definition. The parent sees this
        // on the Allow card and may change it before allowing.
        role: 'child',
      );
      await _root
          .child(FirebaseConfig.joinRequestPath(circleId, _auth.uid!))
          .set(req.toMap());
      await _savePendingCircle(circleId);
      _myRequest = req;
      notifyListeners();
      watchMyRequest(circleId);
      return (req, null);
    } catch (e) {
      return (null, trf(isUrdu, 'svc_joinRequestFailed', {'e': e.toString()}));
    }
  }

  /// Listen to MY request node (child waiting screen). The
  /// listener stays live until [stopWatchingMyRequest].
  void watchMyRequest(String circleId) {
    if (!isAvailable || _auth.uid == null) return;
    _mySub?.cancel();
    _mySub = _root
        .child(FirebaseConfig.joinRequestPath(circleId, _auth.uid!))
        .onValue
        .listen((event) {
      _myRequest = JoinRequest.fromMap(
        circleId,
        _auth.uid!,
        event.snapshot.value,
      );
      notifyListeners();
    });
  }

  /// One-time read of MY request (resume after a restart).
  Future<JoinRequest?> fetchMyRequest(String circleId) async {
    if (!isAvailable || _auth.uid == null) return null;
    try {
      final snap = await _root
          .child(FirebaseConfig.joinRequestPath(circleId, _auth.uid!))
          .get();
      final req = JoinRequest.fromMap(circleId, _auth.uid!, snap.value);
      _myRequest = req;
      notifyListeners();
      return req;
    } catch (_) {
      return null;
    }
  }

  void stopWatchingMyRequest() {
    _mySub?.cancel();
    _mySub = null;
  }

  /// Clear the stored pending circle (joined, denied-and-retried,
  /// or the child gave up). Does NOT delete the server node.
  Future<void> clearPendingCircle() => _savePendingCircle(null);

  /// v0.6.31: the child backs out of the join (wrong role tapped
  /// by mistake). Delete MY pending request node on the server
  /// (best effort — the rules let the owner delete their own
  /// pending request from v7+delete; until those rules are live
  /// the remove is refused and the node simply lingers as
  /// pending, which the parent can Deny), then clear the local
  /// pending state either way so the child is never stuck.
  Future<void> cancelMyRequest() async {
    final circleId = _pendingCircleId;
    _myRequest = null;
    stopWatchingMyRequest();
    if (circleId != null && isAvailable && _auth.uid != null) {
      try {
        await _root
            .child(FirebaseConfig.joinRequestPath(circleId, _auth.uid!))
            .remove();
      } catch (_) {
        // Server node lingers as pending — the parent can Deny
        // it; the child is unblocked regardless.
      }
    }
    await clearPendingCircle();
    notifyListeners();
  }

  // --- parent side ---

  /// Requests per watched circle (v0.6.34: one live subscription
  /// per admin circle, not just the active one — a request in a
  /// non-active circle must surface too).
  final Map<String, Map<String, JoinRequest>> _requestsByCircle = {};

  /// Pending counts per circle, from the live listeners (and the
  /// one-time [refreshAllPending]) — so a request in a non-active
  /// circle is still visible on Home.
  final Map<String, int> _pendingByCircle = {};
  Map<String, int> get pendingByCircle => Map.unmodifiable(_pendingByCircle);

  final Map<String, StreamSubscription<DatabaseEvent>> _circleSubs = {};

  /// The "active" circle whose requests [pendingRequests] returns
  /// (the Map tab card reads this).
  String? _watchingCircleId;

  /// Parent PIN hash used to auto-deny wrong-code requests the
  /// moment they arrive (v0.6.34, set by [watchAdminCircles]).
  String? _verifyPinHash;

  /// Pending requests in the watched (active) circle, newest first.
  List<JoinRequest> get pendingRequests =>
      List.unmodifiable(_pendingInCircle(_watchingCircleId));

  /// Pending requests across EVERY watched admin circle, newest
  /// first (v0.6.34 global overlay). The active circle's list
  /// ([pendingRequests]) is a subset of this.
  List<JoinRequest> get allPendingRequests {
    final list = _requestsByCircle.values
        .expand((m) => m.values)
        .where((r) => r.status == JoinRequestStatus.pending)
        .toList();
    list.sort((a, b) => b.requestedAtMs.compareTo(a.requestedAtMs));
    return List.unmodifiable(list);
  }

  List<JoinRequest> _pendingInCircle(String? circleId) {
    final map = circleId == null ? null : _requestsByCircle[circleId];
    if (map == null) return const [];
    final list = map.values
        .where((r) => r.status == JoinRequestStatus.pending)
        .toList();
    list.sort((a, b) => b.requestedAtMs.compareTo(a.requestedAtMs));
    return list;
  }

  /// Live-listen to one circle's requests (parent, active circle).
  /// Idempotent per circle — a second call for the same circle is
  /// a no-op, a switch re-subscribes. The subscription stays live
  /// when the active circle changes (v0.6.34: the global overlay
  /// watches every admin circle at once), so a request in the old
  /// circle keeps surfacing.
  void watchCircleRequests(String circleId) {
    if (_watchingCircleId == circleId &&
        _circleSubs.containsKey(circleId)) {
      return;
    }
    _watchingCircleId = circleId;
    _subscribeCircle(circleId);
  }

  /// Live-watch EVERY circle this phone parents (v0.6.34, global
  /// overlay): a request in a non-active circle must surface too.
  /// Idempotent — subscribes only to circles not already watched
  /// and drops subscriptions for circles that are no longer admin
  /// (except the active circle, which Home keeps watching).
  /// [pinHash] is remembered so wrong-code requests are auto-denied
  /// the moment they arrive, in every watched circle. Never
  /// notifies by itself — data arrives through the listeners — so
  /// calling it from a widget's didChangeDependencies cannot loop.
  void watchAdminCircles(
    List<CircleInfo> adminCircles, {
    String? pinHash,
  }) {
    _verifyPinHash = pinHash;
    final ids = adminCircles.map((c) => c.id).toSet();
    for (final id in _circleSubs.keys.toList()) {
      if (!ids.contains(id) && id != _watchingCircleId) {
        _circleSubs.remove(id)?.cancel();
        _requestsByCircle.remove(id);
        _pendingByCircle.remove(id);
      }
    }
    for (final c in adminCircles) {
      _subscribeCircle(c.id);
    }
    // A PIN hash that only arrived now (recovered after the first
    // watch) — re-check what is already pending so a wrong code is
    // still denied fast instead of waiting for the next event.
    if (pinHash != null) {
      for (final c in adminCircles) {
        unawaited(_verifyCircleRequests(c.id, pinHash));
      }
    }
  }

  void _subscribeCircle(String circleId) {
    if (_circleSubs.containsKey(circleId)) return;
    if (!isAvailable) return;
    _circleSubs[circleId] = _root
        .child(FirebaseConfig.joinRequestsPath(circleId))
        .onValue
        .listen((event) {
      _onCircleRequests(circleId, event.snapshot.value);
    });
  }

  void _onCircleRequests(String circleId, Object? raw) {
    final map = <String, JoinRequest>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        final req = JoinRequest.fromMap(
          circleId,
          entry.key.toString(),
          entry.value,
        );
        if (req != null) map[req.uid] = req;
      }
    }
    _requestsByCircle[circleId] = map;
    _pendingByCircle[circleId] = map.values
        .where((r) => r.status == JoinRequestStatus.pending)
        .length;
    notifyListeners();
    // v0.6.34: a wrong-code request is auto-denied the moment it
    // arrives, in every watched circle — the child gets a fast
    // "code ghalat tha" without the parent having to look. (Before,
    // the check only ran when Home re-ran its subscription, so a
    // request that arrived while Home was already open sat pending
    // until the next rebuild.)
    final pinHash = _verifyPinHash;
    if (pinHash != null) {
      unawaited(_verifyCircleRequests(circleId, pinHash));
    }
  }

  /// One-time pending counts across every circle this phone
  /// parents (Home init — the live listener only covers the
  /// active circle).
  Future<void> refreshAllPending(List<CircleInfo> adminCircles) async {
    if (!isAvailable) return;
    for (final c in adminCircles) {
      try {
        final snap = await _root
            .child(FirebaseConfig.joinRequestsPath(c.id))
            .get();
        var count = 0;
        final raw = snap.value;
        if (raw is Map) {
          for (final entry in raw.entries) {
            final req = JoinRequest.fromMap(
              c.id,
              entry.key.toString(),
              entry.value,
            );
            if (req != null && req.status == JoinRequestStatus.pending) {
              count++;
            }
          }
        }
        _pendingByCircle[c.id] = count;
      } catch (_) {
        // One circle's read failing must not hide the others.
      }
    }
    notifyListeners();
  }

  /// Does this request's typed PIN match the circle's real parent
  /// PIN? Null hash = cannot verify (parent on a new phone whose
  /// PIN was never recovered) — the parent then decides by hand.
  static bool pinMatches(JoinRequest req, String? pinHash) =>
      pinHash != null && req.pinHashAttempt == pinHash;

  /// Auto-deny every pending request whose PIN hash does not match
  /// the circle's real PIN. Runs when the parent's app starts
  /// watching a circle — the child gets a fast "code ghalat tha"
  /// without the parent having to look.
  Future<void> verifyPendingRequests(
    String circleId,
    String? pinHash,
  ) async {
    if (pinHash == null || !isAvailable) return;
    await _verifyCircleRequests(circleId, pinHash);
  }

  Future<void> _verifyCircleRequests(
    String circleId,
    String pinHash,
  ) async {
    if (!isAvailable) return;
    for (final req in _pendingInCircle(circleId)) {
      if (!pinMatches(req, pinHash)) {
        await deny(circleId, req.uid, reason: JoinDenyReason.wrongCode);
      }
    }
  }

  /// Approve (v0.6.35): the parent ALSO chooses the role the
  /// joiner gets — [role] is written onto the request node as
  /// `approvedRole`, and the child's phone joins with THAT role
  /// (see _joinAfterApproval in join_request_screen.dart). The
  /// joiner's proposal never decides the role. Anything but
  /// 'member' / 'elderly' becomes 'child'. No rules change was
  /// needed: the parent may already update the request node, and
  /// the role is applied by the child's own join (the parent can
  /// NOT write the child's member node or users/{uid}/circles
  /// entry — both are self-write only under rules v7).
  Future<bool> approve(String circleId, String uid, {String role = 'child'}) async {
    if (!isAvailable) return false;
    try {
      await _root
          .child(FirebaseConfig.joinRequestPath(circleId, uid))
          .update(approveUpdate(role));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The update approve() writes (pure — tested): status +
  /// parent-chosen role. The child's phone applies `approvedRole`
  /// when it joins (member node + users/{uid}/circles entry).
  static Map<String, Object> approveUpdate(String role) => {
        'status': JoinRequestStatus.approved.name,
        'approvedRole': normalizeJoinRole(role),
        'decidedAtMs': DateTime.now().millisecondsSinceEpoch,
      };

  Future<bool> deny(
    String circleId,
    String uid, {
    String reason = JoinDenyReason.parentDenied,
  }) async {
    if (!isAvailable) return false;
    try {
      await _root
          .child(FirebaseConfig.joinRequestPath(circleId, uid))
          .update(denyUpdate(reason));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The update deny() writes (pure — tested). Unchanged by
  /// v0.6.35: a denial carries NO role — there is nothing to apply.
  static Map<String, Object> denyUpdate(String reason) => {
        'status': JoinRequestStatus.denied.name,
        'reason': reason,
        'decidedAtMs': DateTime.now().millisecondsSinceEpoch,
      };

  @override
  void dispose() {
    _mySub?.cancel();
    for (final sub in _circleSubs.values) {
      sub.cancel();
    }
    _circleSubs.clear();
    super.dispose();
  }
}
