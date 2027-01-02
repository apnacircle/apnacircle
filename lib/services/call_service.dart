import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';

import '../core/call_ringtone.dart';
import '../core/call_signaling.dart';
import '../l10n/strings.dart';
import '../models/member.dart';
import 'family_service.dart';
import 'firebase_config.dart';
import 'office_hours_service.dart';
import 'sync_service.dart';

/// Audio + video calls between circle members (v0.6.21).
///
/// Tap a member's picture to call them (audio or video); a group
/// call invites several members at once (conference); ANY member
/// can call ANY member — calls are not a parent-only feature.
///
/// Transport: WebRTC peer-to-peer media (phones talk directly),
/// signaling through the Realtime Database node
/// `circles/{circleId}/calls/{callId}` (see call_signaling.dart
/// for the node shape). Group calls are a mesh: every phone
/// connects to every other phone in the call.
///
/// What this service does NOT do (honest limits, v1):
/// * No TURN relay — Google's free public STUN only. Phones
///   behind strict NATs may fail to connect.
/// * No ringing while the receiver's app is fully killed — the
///   in-app ringtone (v0.6.37) only rings while the app runs
///   (open or background with the location service alive); a
///   killed app still gets only the notification-channel siren.
/// * A call needs internet on BOTH phones; offline, startCall
///   returns an error string instead of starting.
///
/// v0.6.37 call fixes (faults re-reported 29 Nov 2026, after the
/// v0.6.34 fix was never verified live on two phones):
/// * Fault #3 (no ringing): there was NO in-app ringtone at all
///   — only a one-shot 3-second notification siren. The incoming
///   call now rings in-app (CallRingtonePlayer, a two-tone phone
///   ring — NOT the SOS siren) from the moment the incoming
///   screen appears until accept / decline / timeout / end.
/// * Faults #1/#2 (no audio, receiver's camera never on): the
///   flow was correct only when every signal arrived in order.
///   Two real loss points: (a) `_onCallChanged` dropped EVERY
///   snapshot of a call I had not answered yet (`_activeCall ==
///   null` → early return), so ICE candidates the caller
///   gathered before I tapped Accept were lost — and (b)
///   `_reconcileSignaling` dropped candidates whose peer
///   connection did not exist yet (`pc == null → continue`) with
///   no retry unless another snapshot happened to arrive. A
///   connection built without the other side's candidates can
///   never complete ICE — a call that looks connected with no
///   media, or one-way media. Both are fixed by BUFFERING:
///   candidates (and answers) for a peer with no connection yet
///   are held and drained the moment the connection is built,
///   and an incoming call's signaling is reconciled into those
///   buffers instead of dropped. A peer connection is also never
///   built without local media any more (it used to silently
///   build a trackless connection), and a dead ICE connection
///   gets one offerer-side ICE restart.
/// * The callee now also gets the caller's 60-second ring
///   timeout: a ringing call nobody answers ends on the callee's
///   side too (before, it rang forever if the caller's phone
///   died mid-ring).
///
/// The UI ([CallScreen]) reads this service through Provider and
/// rebuilds on [notifyListeners]; the Home screen subscribes to
/// [incomingCalls] and opens the incoming-call screen.
enum CallUiState { idle, outgoing, incoming, inCall }

class CallService extends ChangeNotifier {
  CallService({
    required FamilyService family,
    this.onIncomingCall,
    this.officeHours,
    CallRingtonePlayer? ringtonePlayer,
  })  : _family = family,
        _ringtonePlayer = ringtonePlayer ?? CallRingtonePlayer() {
    _family.addListener(_onFamilyChanged);
    _listenToCalls();
  }

  final FamilyService _family;

  /// Fired (once per call) when a ringing call arrives for me —
  /// main.dart wires it to the loud incoming-call notification.
  final Future<void> Function(CallInfo call)? onIncomingCall;

  /// Office hours (v0.6.37, optional): when the active circle is
  /// an office circle and the hours are closed, calls in that
  /// circle are refused — startCall returns an error, answerCall
  /// returns an error, and an incoming call is never registered
  /// (a stale client could still write the node — the callee
  /// simply ignores it). Null in tests / contexts without it.
  final OfficeHoursService? officeHours;

  /// True when calls are closed in the active circle right now
  /// (office circle outside its hours). Family circles are
  /// never closed.
  bool get _callsClosedNow {
    final o = officeHours;
    if (o == null) return false;
    return o.isOffice && !o.isOpen();
  }

  /// The in-app incoming-call ringtone (v0.6.37, fault #3).
  /// Injectable so tests can use a fake player.
  final CallRingtonePlayer _ringtonePlayer;

  /// True while the incoming-call ringtone is ringing (the call
  /// screen can show it; tests can assert the wiring).
  bool get isRinging => _ringtonePlayer.isRinging;

  DatabaseReference get _root => FirebaseDatabase.instanceFor(
        app: Firebase.app(),
        databaseURL: FirebaseConfig.databaseUrl,
      ).ref();

  String? get _circleId => _family.activeCircleId;
  String? get _myUid => _family.myId;
  String _myName({bool isUrdu = false}) =>
      _family.myMember?.name ?? tr(isUrdu, 'family');

  final List<StreamSubscription<DatabaseEvent>> _subs = [];
  final _incomingController = StreamController<CallInfo>.broadcast();

  /// A ringing call for me, not yet answered/declined.
  Stream<CallInfo> get incomingCalls => _incomingController.stream;

  CallInfo? _incomingCall;
  CallInfo? get incomingCall => _incomingCall;

  CallInfo? _activeCall;
  CallInfo? get activeCall => _activeCall;

  CallUiState get state {
    if (_incomingCall != null) return CallUiState.incoming;
    if (_activeCall == null) return CallUiState.idle;
    if (_activeCall!.state == CallState.active) return CallUiState.inCall;
    return CallUiState.outgoing;
  }

  /// My local camera/mic stream (null until a call starts).
  MediaStream? _localStream;
  MediaStream? get localStream => _localStream;

  /// Remote streams by peer uid.
  final Map<String, MediaStream> _remoteStreams = {};
  Map<String, MediaStream> get remoteStreams =>
      Map.unmodifiable(_remoteStreams);

  /// Display names of the remote peers (from the members list).
  String nameFor(String uid, {bool isUrdu = false}) {
    for (final m in _family.members) {
      if (m.id == uid) return m.name;
    }
    return tr(isUrdu, 'family');
  }

  bool _isMuted = false;
  bool get isMuted => _isMuted;

  bool _isCameraOff = false;
  bool get isCameraOff => _isCameraOff;

  bool _isSpeakerOn = false;
  bool get isSpeakerOn => _isSpeakerOn;

  DateTime? _activeSince;
  Duration get callDuration => _activeSince == null
      ? Duration.zero
      : DateTime.now().difference(_activeSince!);

  final Map<String, RTCPeerConnection> _peerConnections = {};

  /// Answers already applied, by peer uid → the SDP that was
  /// applied. A FRESH answer (a different SDP — the other side
  /// re-answered after an ICE restart) must still be applied,
  /// so the value, not just the key, is compared.
  final Map<String, String> _appliedAnswers = {};

  /// Offers already answered, by peer uid → the offer SDP that
  /// was answered. Same rule as answers: a fresh offer (ICE
  /// restart) with a different SDP is re-answered on the same
  /// peer connection instead of ignored.
  final Map<String, String> _appliedOffers = {};

  final Map<String, Set<String>> _addedCandidates = {};

  /// v0.6.37 (faults #1/#2): ICE candidates for a peer whose
  /// connection does not exist yet are BUFFERED here instead of
  /// dropped — they are drained into the connection the moment
  /// it is built (see _drainPendingFor). Each entry keeps its
  /// node key so a re-fired snapshot never queues a duplicate.
  final Map<
      String,
      List<
          ({
            String candidate,
            String? sdpMid,
            int? sdpMLineIndex,
            String key
          })>> _pendingCandidates = {};

  /// v0.6.37: same buffering for answers whose connection does
  /// not exist yet (latest answer per peer wins).
  final Map<String, ({String sdp, String type})> _pendingAnswers = {};

  /// Last known ICE connection state per peer (v0.6.37): the
  /// call screen shows "Connecting…" until one peer is
  /// connected, and a disconnected/failed state triggers one
  /// offerer-side ICE restart per peer (see _iceRestarted).
  final Map<String, RTCIceConnectionState> _iceStates = {};
  final Set<String> _iceRestarted = {};

  /// v0.6.45 (audio call stuck on "Connecting…", reported live
  /// 2 Jan 2027 — video connected, audio never did, same Wi-Fi):
  /// a candidate applied before the remote description exists
  /// throws and was only retried if another snapshot happened to
  /// arrive; when none did, ICE never completed. Failed
  /// candidates now schedule a debounced re-read/reconcile, and
  /// a per-peer watchdog restarts ICE once when a connection is
  /// still not connected 20 s after it was built.
  Timer? _candidateRetryTimer;
  final Map<String, Timer> _connectWatchdogs = {};

  /// True when at least one peer connection is ICE-connected.
  bool get isAnyPeerConnected => _iceStates.values.any(
        (s) =>
            s == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            s == RTCIceConnectionState.RTCIceConnectionStateCompleted,
      );

  /// True while a call is up but no peer is ICE-connected yet —
  /// the call screen shows "Connecting…" so a silent dead call
  /// never looks like a live one.
  bool get isConnecting => _activeCall != null && !isAnyPeerConnected;

  Timer? _ringTimer;

  /// v0.6.37: the callee-side ring timeout. The caller ends an
  /// unanswered call after 60 s (see _ringTimer), but the callee
  /// used to ring FOREVER when the caller's phone died mid-ring
  /// (no 'ended' ever arrived). Now the callee also stops after
  /// 60 s.
  Timer? _incomingTimeoutTimer;

  /// My uid, for the call screen (the outgoing title must exclude
  /// me — see outgoingTitleUids in call_signaling.dart).
  String? get myUid => _myUid;

  /// The circle the calls listeners are attached to. FamilyService
  /// notifies on every location / battery / alert update (live
  /// location streams in constantly), and _onFamilyChanged used to
  /// tear the calls listeners down and rebuild them on EVERY such
  /// notification — any offer / answer / ICE candidate written in
  /// the gap was missed, and the re-subscribe's onChildAdded replay
  /// was dropped, so a call could sit "connected" with no media
  /// either way (v0.6.34 faults #1/#2). The listeners now move
  /// only when the circle itself changes.
  String? _listeningCircleId;

  /// Peer uids with an offer/answer currently being built.
  /// _offerTo / _answerOffer are async and are called from several
  /// places at once (startCall, answerCall, the mesh loop, the
  /// reconcile path); the _peerConnections guard is only checked
  /// before the first await, so two concurrent calls for the same
  /// peer both passed it and built two peer connections — two
  /// answers (last write wins) and interleaved ICE candidates.
  /// This set is checked synchronously, so the second concurrent
  /// build is refused before any await runs.
  final Set<String> _connectingPeers = {};

  // --- Listening -------------------------------------------------

  void _onFamilyChanged() {
    // A new circle (or a fresh sign-in) means a new calls node.
    _listenToCalls();
  }

  void _listenToCalls() {
    final circleId = _circleId;
    if (circleId == null || !_family.isSynced) {
      // No circle to listen to — drop any stale subscriptions.
      if (_listeningCircleId != null) {
        for (final s in _subs) {
          unawaited(s.cancel());
        }
        _subs.clear();
        _listeningCircleId = null;
      }
      return;
    }
    // v0.6.34: FamilyService notifies on every location / battery
    // / alert update, and this runs on every notification — but
    // re-subscribing the calls listeners on each one cancels the
    // stream mid-call-setup and swallows signaling written in the
    // gap (faults #1/#2: a call that looks connected with no
    // media). Only move the listeners when the circle changes.
    if (_listeningCircleId == circleId) return;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _listeningCircleId = circleId;
    final callsRef = _root.child(FirebaseConfig.circleCallsPath(circleId));
    _subs.add(
      callsRef.onChildAdded.listen((event) {
        _onCallAdded(event.snapshot);
      }),
    );
    _subs.add(
      callsRef.onChildChanged.listen((event) {
        _onCallChanged(event.snapshot);
      }),
    );
  }

  void _onCallAdded(DataSnapshot snapshot) {
    final call = _parseCall(snapshot);
    if (call == null) return;
    final myUid = _myUid;
    if (myUid == null) return;
    // v0.6.34: a re-subscribe replays the call I am already in
    // (onChildAdded fires for existing children) — the offer /
    // answer / ICE in that snapshot must be reconciled, not
    // dropped. Dropping it is what left calls "connected" with no
    // media (faults #1/#2).
    if (_activeCall?.id == call.id) {
      unawaited(_reconcileSignaling(call, snapshot));
      return;
    }
    // My own outgoing call: tracked by startCall, not as incoming.
    if (call.from == myUid) return;
    // A ringing call for me, fresh enough, while I am free.
    if (!call.isRingingFor(myUid)) return;
    if (isCallStale(call, nowMs: DateTime.now().millisecondsSinceEpoch)) {
      return;
    }
    if (_activeCall != null || _incomingCall != null) return;
    // v0.6.37: an office circle that is closed takes NO calls —
    // a stale client on the caller's side could still write the
    // node; the callee simply never registers it, so no screen
    // appears and no ringtone plays.
    if (_callsClosedNow) return;
    _incomingCall = call;
    _incomingController.add(call);
    // v0.6.37 (fault #3): RING, in the app, from the moment the
    // incoming screen appears. Before this there was no in-app
    // ringtone at all — only a one-shot 3-second notification
    // siren — so the receiver never knew a call was coming.
    unawaited(_ringtonePlayer.ring());
    // v0.6.37: the callee-side ring timeout — a ringing call
    // nobody answers ends here too (the caller's phone may have
    // died mid-ring, so no 'ended' ever arrives).
    _incomingTimeoutTimer?.cancel();
    final callId = call.id;
    _incomingTimeoutTimer = Timer(
      const Duration(milliseconds: callRingTimeoutMs),
      () {
        if (_incomingCall?.id == callId) {
          unawaited(_declineIncomingLocally(call));
        }
      },
    );
    unawaited(onIncomingCall?.call(call));
    // v0.6.37 (faults #1/#2): reconcile the incoming call's
    // signaling into the pending buffers NOW — the caller has
    // already written ICE candidates, and they must not be lost
    // while the user decides whether to answer. Offers are NOT
    // auto-answered here (see _reconcileSignaling: the offers
    // branch only answers once _activeCall is set); candidates
    // and answers are buffered and drained when the connection
    // is built after Accept.
    unawaited(_reconcileSignaling(call, snapshot));
    notifyListeners();
  }

  /// Decline an incoming call locally (callee-side timeout or
  /// the caller hanging up before I answer): stop the ringtone,
  /// clear the incoming call, and tell the caller I declined
  /// (best effort) so their phone stops ringing for me.
  Future<void> _declineIncomingLocally(CallInfo call) async {
    _incomingTimeoutTimer?.cancel();
    _incomingTimeoutTimer = null;
    if (_incomingCall?.id != call.id) return;
    _incomingCall = null;
    await _ringtonePlayer.stop();
    notifyListeners();
    final myUid = _myUid;
    if (myUid == null) return;
    try {
      await _callRef(call).child('participants').child(myUid).set('declined');
    } catch (_) {
      // Best effort — clearing locally is what matters.
    }
  }

  void _onCallChanged(DataSnapshot snapshot) {
    final call = _parseCall(snapshot);
    if (call == null) return;
    final myUid = _myUid;
    if (myUid == null) return;
    // A call that ended: close everything on my side.
    if (call.state == CallState.ended) {
      if (_activeCall?.id == call.id || _incomingCall?.id == call.id) {
        unawaited(_closeCallLocally());
      }
      return;
    }
    // v0.6.37 (faults #1/#2): a snapshot of the call ringing
    // FOR ME is still worth reconciling — its ICE candidates are
    // buffered (offers are not auto-answered until I accept).
    // Before this, the early return below dropped every such
    // snapshot, so candidates the caller gathered before I
    // tapped Accept were lost for good.
    if (_incomingCall?.id == call.id && _activeCall?.id != call.id) {
      unawaited(_reconcileSignaling(call, snapshot));
      return;
    }
    // Not my call — ignore.
    if (_activeCall?.id != call.id) return;
    _activeCall = call;
    // The call went live when the first callee joined.
    if (call.state == CallState.active && _activeSince == null) {
      _activeSince = DateTime.now();
    }
    // Mesh: a new participant joined — the SMALLER uid offers
    // the connection (one offer per pair, never two: if I offered
    // and they offered too, we would build two connections).
    for (final uid in call.joinedUids) {
      if (uid == myUid) continue;
      if (!shouldOfferTo(myUid, uid)) continue;
      if (_peerConnections.containsKey(uid)) continue;
      unawaited(_offerTo(uid));
    }
    // Offers / answers / candidates arrive inside the same node
    // snapshot — reconcile them below.
    unawaited(_reconcileSignaling(call, snapshot));
    notifyListeners();
  }

  CallInfo? _parseCall(DataSnapshot snapshot) {
    final key = snapshot.key;
    if (key == null) return null;
    final value = snapshot.value;
    if (value is! Map) return null;
    try {
      return CallInfo.fromMap(
        key,
        _circleId ?? '',
        SyncService.asMap(value),
      );
    } catch (_) {
      return null;
    }
  }

  /// Apply offers / answers / ICE candidates carried by a fresh
  /// snapshot of my active call. Each item is applied once —
  /// _appliedAnswers / _appliedOffers / _addedCandidates remember
  /// what is done, because onChildChanged fires again for every
  /// small change.
  ///
  /// v0.6.37 (faults #1/#2) — two loss points closed here:
  /// * Candidates (and answers) for a peer with NO connection
  ///   yet are BUFFERED (_pendingCandidates / _pendingAnswers)
  ///   and drained when the connection is built, instead of
  ///   dropped (`pc == null → continue`). A connection built
  ///   without the other side's candidates can never complete
  ///   ICE — that was a call that looked connected with no
  ///   media, or one-way media.
  /// * Offers are answered ONLY once I am actually in the call
  ///   (`_activeCall` set) — this method also runs for a
  ///   still-ringing incoming call, where it must only buffer
  ///   candidates, never auto-answer before I tap Accept.
  ///   A FRESH offer for an existing connection (a different SDP
  ///   — the other side's ICE restart) is re-answered on the
  ///   same peer connection, and a fresh answer is applied the
  ///   same way.
  Future<void> _reconcileSignaling(
    CallInfo call,
    DataSnapshot snapshot,
  ) async {
    final myUid = _myUid;
    if (myUid == null) return;
    final value = snapshot.value;
    if (value is! Map) return;
    final map = SyncService.asMap(value);

    // An offer addressed to me: answer it — but only once I am
    // in the call. The sender is in the payload (any participant
    // can offer me in a mesh, not just the caller); fall back to
    // the caller for old nodes.
    final offers = map['offers'];
    if (offers is Map) {
      final mine = parseSdpPayload(offers[myUid]);
      if (mine != null) {
        final sender = mine.from ?? call.from;
        if (sender != myUid && _activeCall?.id == call.id) {
          if (!_peerConnections.containsKey(sender)) {
            await _answerOffer(call, mine, sender);
          } else if (_appliedOffers[sender] != mine.sdp) {
            // A fresh offer on an existing connection — an ICE
            // restart from the other side. Re-answer on the
            // same peer connection (a new offer must never be
            // ignored, or the restart dies silently).
            await _reAnswerOffer(call, mine, sender);
          }
        }
      }
    }

    // Answers from peers I offered to: complete those connections.
    final answers = map['answers'];
    if (answers is Map) {
      for (final e in answers.entries) {
        final uid = e.key.toString();
        if (uid == myUid) continue;
        final answer = parseSdpPayload(e.value);
        if (answer == null) continue;
        final pc = _peerConnections[uid];
        if (pc == null) {
          // No connection yet — buffer the latest answer; it is
          // drained when the connection is built.
          _pendingAnswers[uid] = (sdp: answer.sdp, type: answer.type);
          continue;
        }
        // The same answer twice is a no-op; a FRESH answer
        // (different SDP — the re-answer to my ICE restart) is
        // applied, or the restart never completes.
        if (_appliedAnswers[uid] == answer.sdp) continue;
        try {
          await pc.setRemoteDescription(
            RTCSessionDescription(answer.sdp, answer.type),
          );
          _appliedAnswers[uid] = answer.sdp;
          // v0.6.45: candidates that failed before this answer
          // landed (no remote description yet) get retried now.
          _scheduleCandidateRetry();
        } catch (_) {
          // A late/duplicate answer is harmless — ignore it.
        }
      }
    }

    // ICE candidates from every other peer, per sender.
    final candidates = map['candidates'];
    if (candidates is Map) {
      for (final e in candidates.entries) {
        final uid = e.key.toString();
        if (uid == myUid) continue;
        final perSender = e.value;
        if (perSender is! Map) continue;
        final seen = _addedCandidates.putIfAbsent(uid, () => <String>{});
        for (final c in perSender.entries) {
          final key = c.key.toString();
          if (seen.contains(key)) continue;
          final parsed = parseIceCandidatePayload(c.value);
          if (parsed == null) continue;
          final pc = _peerConnections[uid];
          if (pc == null) {
            // No connection yet — buffer it (dedupe by node
            // key); it is drained when the connection is built.
            // Dropping it here was fault #1/#2: candidates the
            // caller gathered before I answered were lost.
            final pending = _pendingCandidates.putIfAbsent(uid, () => []);
            if (!pending.any((p) => p.key == key)) {
              pending.add((
                candidate: parsed.candidate,
                sdpMid: parsed.sdpMid,
                sdpMLineIndex: parsed.sdpMLineIndex,
                key: key,
              ));
            }
            continue;
          }
          try {
            await pc.addCandidate(
              RTCIceCandidate(
                parsed.candidate,
                parsed.sdpMid,
                parsed.sdpMLineIndex,
              ),
            );
            seen.add(key);
          } catch (_) {
            // v0.6.45: usually "no remote description yet" — the
            // candidate stays unseen and a retry reconcile is
            // scheduled, instead of waiting for a snapshot that
            // may never come (audio call stuck on Connecting…).
            _scheduleCandidateRetry();
          }
        }
      }
    }
  }

  /// Drain the buffered answer + candidates for [peerUid] into a
  /// just-built peer connection. Called from
  /// [_createPeerConnection] the moment the connection lands in
  /// [_peerConnections], so nothing written while it was being
  /// built is ever lost.
  Future<void> _drainPendingFor(
    String peerUid,
    RTCPeerConnection pc,
  ) async {
    final answer = _pendingAnswers.remove(peerUid);
    if (answer != null && _appliedAnswers[peerUid] != answer.sdp) {
      try {
        await pc.setRemoteDescription(
          RTCSessionDescription(answer.sdp, answer.type),
        );
        _appliedAnswers[peerUid] = answer.sdp;
      } catch (_) {
        // A stale buffered answer — the live reconcile path
        // re-applies the current one on the next snapshot.
      }
    }
    final pending = _pendingCandidates.remove(peerUid);
    if (pending == null) return;
    final seen = _addedCandidates.putIfAbsent(peerUid, () => <String>{});
    for (final c in pending) {
      if (seen.contains(c.key)) continue;
      try {
        await pc.addCandidate(
          RTCIceCandidate(c.candidate, c.sdpMid, c.sdpMLineIndex),
        );
        seen.add(c.key);
      } catch (_) {
        // v0.6.45: drained before the remote description exists
        // (the answerer path drains inside _createPeerConnection,
        // before setRemoteDescription(offer)) — keep it pending
        // and retry, never drop it.
        _pendingCandidates.putIfAbsent(peerUid, () => []).add(c);
        _scheduleCandidateRetry();
      }
    }
  }

  // --- Starting / answering / ending ------------------------------

  /// Start a call to [callees]. Returns null on success, or a
  /// plain-words error when the call cannot start (offline, no
  /// permission, already in a call).
  Future<String?> startCall({
    required List<Member> callees,
    required CallType type,
    bool isUrdu = false,
  }) async {
    // v0.6.37: the office circle is closed — no calls in it
    // until the next start time. (Per office circle only; a
    // family circle is never closed.)
    if (_callsClosedNow) return tr(isUrdu, 'office_closedCall');
    if (_activeCall != null || _incomingCall != null) {
      return tr(isUrdu, 'svc_callAlreadyInCall');
    }
    final circleId = _circleId;
    final myUid = _myUid;
    if (!_family.isSynced || circleId == null || myUid == null) {
      return tr(isUrdu, 'svc_callNeedSync');
    }
    final others = callees.where((m) => m.id != myUid).toList();
    if (others.isEmpty) {
      return tr(isUrdu, 'svc_callPickSomeone');
    }
    final permError = await _ensureMediaPermissions(type, isUrdu: isUrdu);
    if (permError != null) return permError;

    final callsRef = _root.child(FirebaseConfig.circleCallsPath(circleId));
    final callRef = callsRef.push();
    final callId = callRef.key;
    if (callId == null) return tr(isUrdu, 'svc_callStartFailed');
    final participants = <String, String>{myUid: 'joined'};
    for (final m in others) {
      participants[m.id] = 'invited';
    }
    final call = CallInfo(
      id: callId,
      circleId: circleId,
      from: myUid,
      fromName: _myName(isUrdu: isUrdu),
      type: type,
      state: CallState.ringing,
      participants: participants,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    try {
      await callRef.set(call.toMap());
    } catch (_) {
      return tr(isUrdu, 'svc_callNoInternet');
    }
    _activeCall = call;
    final mediaError = await _openLocalMedia(type, isUrdu: isUrdu);
    if (mediaError != null) {
      await callRef.remove().catchError((_) {});
      _activeCall = null;
      return mediaError;
    }
    // Offer a connection to every callee with a LARGER uid than
    // mine (the smaller uid offers — see _onCallChanged; a callee
    // with a smaller uid offers to ME when they join).
    for (final m in others) {
      if (shouldOfferTo(myUid, m.id)) {
        await _offerTo(m.id);
      }
    }
    notifyListeners();
    // Nobody answered in 60 seconds: end it (missed call).
    _ringTimer?.cancel();
    _ringTimer = Timer(const Duration(milliseconds: callRingTimeoutMs), () {
      if (_activeCall?.id == callId &&
          _activeCall?.state == CallState.ringing) {
        unawaited(endCall());
      }
    });
    return null;
  }

  /// Answer the ringing incoming call. Returns an error string
  /// when answering fails (no permission, no camera/mic).
  Future<String?> answerCall({bool isUrdu = false}) async {
    final call = _incomingCall;
    if (call == null) return tr(isUrdu, 'svc_callNoIncoming');
    // v0.6.37: the office closed while the call was ringing
    // (the close hook ends active calls; a still-ringing
    // incoming call is refused here instead of answered).
    if (_callsClosedNow) {
      await _declineIncomingLocally(call);
      return tr(isUrdu, 'office_closedCall');
    }
    // v0.6.37 (fault #3): stop ringing the moment I tap Accept —
    // the ringtone must never keep playing into the call.
    _incomingTimeoutTimer?.cancel();
    _incomingTimeoutTimer = null;
    await _ringtonePlayer.stop();
    final myUid = _myUid;
    if (myUid == null) return tr(isUrdu, 'svc_callNotSignedIn');
    final permError = await _ensureMediaPermissions(call.type, isUrdu: isUrdu);
    if (permError != null) return permError;
    final mediaError = await _openLocalMedia(call.type, isUrdu: isUrdu);
    if (mediaError != null) return mediaError;
    _incomingCall = null;
    _activeCall = call.copyWith(state: CallState.active);
    _activeSince = DateTime.now();
    try {
      final callRef = _callRef(call);
      await callRef.child('participants').child(myUid).set('joined');
      await callRef.child('state').set('active');
      // The offer addressed to me is already in the node (the
      // caller wrote it) — _reconcileSignaling picks it up from
      // the next snapshot; read it once directly too, in case the
      // snapshot already passed.
      final offerSnap = await callRef.child('offers').child(myUid).get();
      final offer = parseSdpPayload(offerSnap.value);
      if (offer != null) {
        final sender = offer.from ?? call.from;
        if (sender != myUid) {
          await _answerOffer(call, offer, sender);
        }
      }
      // v0.6.37 (faults #1/#2): re-read the whole node once the
      // connection exists and reconcile it — the caller's ICE
      // candidates (buffered while I was still ringing) are
      // drained into the connection here, so the call does not
      // depend on another snapshot arriving to heal.
      final nodeSnap = await callRef.get();
      if (nodeSnap.value is Map) {
        await _reconcileSignaling(_activeCall ?? call, nodeSnap);
      }
    } catch (_) {
      // Signaling hiccup — the call may still connect via the
      // listener path; if not, the user ends it from the screen.
    }
    // Mesh: offer connections to the already-joined participants
    // with a LARGER uid than mine (smaller uid offers — the
    // others offer to me when they see me join).
    for (final uid in call.joinedUids) {
      if (uid == myUid) continue;
      if (!shouldOfferTo(myUid, uid)) continue;
      if (_peerConnections.containsKey(uid)) continue;
      unawaited(_offerTo(uid));
    }
    notifyListeners();
    return null;
  }

  /// Decline the ringing incoming call (the caller sees me as
  /// 'declined' and their phone stops ringing for me).
  Future<void> declineCall() async {
    final call = _incomingCall;
    if (call == null) return;
    // v0.6.37 (fault #3): stop ringing the moment I decline.
    _incomingTimeoutTimer?.cancel();
    _incomingTimeoutTimer = null;
    await _ringtonePlayer.stop();
    final myUid = _myUid;
    _incomingCall = null;
    notifyListeners();
    if (myUid == null) return;
    try {
      await _callRef(call).child('participants').child(myUid).set('declined');
    } catch (_) {
      // Best effort — declining locally is what matters.
    }
  }

  /// End the active call (or the outgoing ring). Sets state to
  /// 'ended' so every phone closes, then the caller deletes the
  /// node a moment later so nobody is left on a dead call.
  Future<void> endCall() async {
    final call = _activeCall ?? _incomingCall;
    if (call == null) return;
    final wasCaller = call.from == _myUid;
    try {
      await _callRef(call).child('state').set('ended');
    } catch (_) {
      // Best effort — closing locally is what matters.
    }
    if (wasCaller) {
      final ref = _callRef(call);
      unawaited(
        Future.delayed(const Duration(seconds: 2), () {
          ref.remove().catchError((_) {});
        }),
      );
    }
    await _closeCallLocally();
  }

  Future<void> _closeCallLocally() async {
    _ringTimer?.cancel();
    _ringTimer = null;
    _incomingTimeoutTimer?.cancel();
    _incomingTimeoutTimer = null;
    // v0.6.37 (fault #3): never leave the ringtone playing past
    // the end of a call (ended remotely, declined, timed out).
    await _ringtonePlayer.stop();
    _incomingCall = null;
    _activeCall = null;
    _activeSince = null;
    _isMuted = false;
    _isCameraOff = false;
    _isSpeakerOn = false;
    // v0.6.34: hand the speaker back — a video call turns it on
    // at the start, so a call that ends must not leave it on.
    try {
      await Helper.setSpeakerphoneOn(false);
    } catch (_) {}
    for (final pc in _peerConnections.values) {
      try {
        await pc.close();
      } catch (_) {}
    }
    _peerConnections.clear();
    _connectingPeers.clear();
    _appliedAnswers.clear();
    _appliedOffers.clear();
    _addedCandidates.clear();
    _pendingCandidates.clear();
    _pendingAnswers.clear();
    _iceStates.clear();
    _iceRestarted.clear();
    _candidateRetryTimer?.cancel();
    _candidateRetryTimer = null;
    for (final t in _connectWatchdogs.values) {
      t.cancel();
    }
    _connectWatchdogs.clear();
    _remoteStreams.clear();
    await _closeLocalMedia();
    notifyListeners();
  }

  // --- Peer connections --------------------------------------------

  Future<void> _offerTo(String peerUid) async {
    final call = _activeCall;
    if (call == null) return;
    if (_peerConnections.containsKey(peerUid)) return;
    // v0.6.34: synchronous guard — two concurrent offers for the
    // same peer (startCall + the mesh loop, or a re-fired
    // snapshot) used to both pass the containsKey check before
    // either insert ran, building two peer connections whose
    // answers fought and whose ICE interleaved.
    if (!_connectingPeers.add(peerUid)) return;
    try {
      // v0.6.37 (fault #2): never build a connection without
      // local media — open it first if it is missing (a mesh
      // re-offer can reach here after media was closed). A
      // connection built with no tracks sends nothing, and the
      // other side sees a "connected" call with no video.
      if (_localStream == null) {
        final mediaError = await _openLocalMedia(call.type);
        if (mediaError != null) {
          _connectingPeers.remove(peerUid);
          return;
        }
      }
      final pc = await _createPeerConnection(peerUid);
      final offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      await _callRef(call).child('offers').child(peerUid).set(
            sdpPayload(
              sdp: offer.sdp ?? '',
              type: offer.type ?? 'offer',
              from: _myUid,
            ),
          );
      // v0.6.37 (faults #1/#2): re-read the node once the
      // connection exists — anything the peer wrote while the
      // connection was being built (their answer, their
      // candidates) is applied here instead of waiting for
      // another snapshot that may never come.
      await _reReadAndReconcile(call);
    } catch (_) {
      // The peer may have left already — ignore. A failed build
      // must not block the peer forever: drop the guard and any
      // half-built connection so a later offer can retry.
      _connectingPeers.remove(peerUid);
      final pc = _peerConnections.remove(peerUid);
      try {
        await pc?.close();
      } catch (_) {}
    }
  }

  Future<void> _answerOffer(
    CallInfo call,
    ({String sdp, String type, String? from}) offer,
    String senderUid,
  ) async {
    if (_peerConnections.containsKey(senderUid)) return;
    // v0.6.34: same synchronous guard as _offerTo — the direct
    // read in answerCall and the listener reconcile path run
    // concurrently and used to build two connections for one peer.
    if (!_connectingPeers.add(senderUid)) return;
    try {
      // v0.6.37 (fault #2): same media guard as _offerTo — a
      // connection answered with no local tracks sends no audio
      // and no video, so the other side hears nothing and sees
      // no camera. (answerCall opens media first, but the
      // reconcile path can reach here on its own.)
      if (_localStream == null) {
        final mediaError = await _openLocalMedia(call.type);
        if (mediaError != null) {
          _connectingPeers.remove(senderUid);
          return;
        }
      }
      final pc = await _createPeerConnection(senderUid);
      await pc.setRemoteDescription(
        RTCSessionDescription(offer.sdp, offer.type),
      );
      _appliedOffers[senderUid] = offer.sdp;
      final answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      await _callRef(call).child('answers').child(_myUid!).set(
            sdpPayload(sdp: answer.sdp ?? '', type: answer.type ?? 'answer'),
          );
      // v0.6.37 (faults #1/#2): re-read after answering — the
      // caller's candidates written while the connection was
      // being built are applied here.
      await _reReadAndReconcile(call);
    } catch (_) {
      // The caller may have hung up — ignore. Drop the guard and
      // any half-built connection so a later offer can retry.
      _connectingPeers.remove(senderUid);
      final pc = _peerConnections.remove(senderUid);
      try {
        await pc?.close();
      } catch (_) {}
    }
  }

  /// v0.6.45: debounced retry of signaling reconcile after a
  /// candidate failed to apply (see _candidateRetryTimer).
  void _scheduleCandidateRetry() {
    _candidateRetryTimer?.cancel();
    _candidateRetryTimer = Timer(const Duration(seconds: 2), () {
      final call = _activeCall;
      if (call != null) unawaited(_reReadAndReconcile(call));
    });
  }

  /// Re-answer a FRESH offer on an EXISTING peer connection —
  /// the other side's ICE restart (v0.6.37). The offer SDP
  /// differs from the one already answered, so it is applied on
  /// the same connection instead of ignored (the old code only
  /// answered offers for peers with no connection at all, which
  /// silently killed every ICE restart).
  Future<void> _reAnswerOffer(
    CallInfo call,
    ({String sdp, String type, String? from}) offer,
    String senderUid,
  ) async {
    final pc = _peerConnections[senderUid];
    if (pc == null) return;
    try {
      await pc.setRemoteDescription(
        RTCSessionDescription(offer.sdp, offer.type),
      );
      _appliedOffers[senderUid] = offer.sdp;
      final answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      await _callRef(call).child('answers').child(_myUid!).set(
            sdpPayload(sdp: answer.sdp ?? '', type: answer.type ?? 'answer'),
          );
    } catch (_) {
      // A stale restart offer — the connection keeps running on
      // its current description.
    }
  }

  /// One-shot re-read of the call node + reconcile (v0.6.37).
  /// Used right after a connection is built, so signaling
  /// written during the build is applied immediately instead of
  /// waiting for another snapshot. Never throws.
  Future<void> _reReadAndReconcile(CallInfo call) async {
    try {
      final snap = await _callRef(call).get();
      if (snap.value is Map && _activeCall?.id == call.id) {
        await _reconcileSignaling(_activeCall!, snap);
      }
    } catch (_) {
      // Best effort — the listener path still reconciles the
      // next snapshot.
    }
  }

  /// One offerer-side ICE restart for [peerUid] (v0.6.37): when
  /// a connection goes disconnected/failed, the SMALLER uid
  /// (the offerer for that pair) sends a fresh offer with
  /// iceRestart, and the other side re-answers it on the same
  /// connection (see _reAnswerOffer). Only once per peer per
  /// call — a restart that fails leaves the call up for the user
  /// to end, never a restart loop.
  Future<void> _restartIce(String peerUid, RTCPeerConnection pc) async {
    final call = _activeCall;
    if (call == null) return;
    try {
      final offer = await pc.createOffer({'iceRestart': true});
      await pc.setLocalDescription(offer);
      await _callRef(call).child('offers').child(peerUid).set(
            sdpPayload(
              sdp: offer.sdp ?? '',
              type: offer.type ?? 'offer',
              from: _myUid,
            ),
          );
    } catch (_) {
      // The restart offer failed — the call stays up; the user
      // ends it from the screen if media never recovers.
    }
  }

  Future<RTCPeerConnection> _createPeerConnection(String peerUid) async {
    final pc = await createPeerConnection(callRtcConfiguration);
    final local = _localStream;
    // v0.6.37 (fault #2): NEVER build a connection with no local
    // tracks. The old code silently skipped the loop when the
    // stream was null, and the other side then got a "connected"
    // call with no audio and no video from me — my camera
    // "never turned on". Fail loudly instead: the caller
    // (_offerTo / _answerOffer) opens media first and drops the
    // build guard, so a later retry can succeed.
    if (local == null) {
      try {
        await pc.close();
      } catch (_) {}
      throw StateError('No local media stream for $peerUid');
    }
    for (final track in local.getTracks()) {
      await pc.addTrack(track, local);
    }
    pc.onIceCandidate = (candidate) {
      final call = _activeCall;
      final myUid = _myUid;
      if (call == null || myUid == null) return;
      if (candidate.candidate == null) return;
      unawaited(
        _callRef(call)
            .child('candidates')
            .child(myUid)
            .push()
            .set(
              iceCandidatePayload(
                candidate: candidate.candidate!,
                sdpMid: candidate.sdpMid,
                sdpMLineIndex: candidate.sdpMLineIndex,
              ),
            )
            .catchError((_) {}),
      );
    };
    pc.onTrack = (event) {
      final stream = event.streams.isNotEmpty ? event.streams.first : null;
      if (stream != null) {
        _remoteStreams[peerUid] = stream;
        notifyListeners();
      }
    };
    pc.onAddStream = (stream) {
      _remoteStreams[peerUid] = stream;
      notifyListeners();
    };
    // v0.6.37 (faults #1/#2): watch the ICE connection state.
    // Before this, nothing watched it — a connection that went
    // dead showed nothing wrong, and the user sat on a silent
    // call. Now the call screen shows "Connecting…" until a peer
    // connects, and a disconnected/failed connection gets one
    // offerer-side ICE restart (the smaller uid offers for the
    // pair — see shouldOfferTo).
    pc.onIceConnectionState = (state) {
      _iceStates[peerUid] = state;
      notifyListeners();
      if ((state == RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
              state == RTCIceConnectionState.RTCIceConnectionStateFailed) &&
          !_iceRestarted.contains(peerUid) &&
          _activeCall != null &&
          _myUid != null &&
          shouldOfferTo(_myUid!, peerUid)) {
        _iceRestarted.add(peerUid);
        unawaited(_restartIce(peerUid, pc));
      }
    };
    _peerConnections[peerUid] = pc;
    // v0.6.45 watchdog: still not ICE-connected 20 s after the
    // connection was built means signaling lost something (the
    // live audio-call fault). The offerer restarts ICE once;
    // the answerer re-reads the node so any missed offer /
    // candidates are applied.
    _connectWatchdogs[peerUid]?.cancel();
    _connectWatchdogs[peerUid] = Timer(const Duration(seconds: 20), () {
      final call = _activeCall;
      final myUid = _myUid;
      if (call == null || myUid == null) return;
      if (_peerConnections[peerUid] != pc) return;
      final state = _iceStates[peerUid];
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        return;
      }
      if (shouldOfferTo(myUid, peerUid) && !_iceRestarted.contains(peerUid)) {
        _iceRestarted.add(peerUid);
        unawaited(_restartIce(peerUid, pc));
      } else {
        unawaited(_reReadAndReconcile(call));
      }
    });
    // v0.6.37: drain anything buffered for this peer (answers /
    // candidates written while the connection was being built)
    // the moment the connection exists.
    await _drainPendingFor(peerUid, pc);
    return pc;
  }

  // --- Local media ---------------------------------------------------

  Future<String?> _ensureMediaPermissions(
    CallType type, {
    bool isUrdu = false,
  }) async {
    try {
      final mic = await Permission.microphone.request();
      if (!mic.isGranted) {
        return tr(isUrdu, 'svc_callMicPermission');
      }
      if (type == CallType.video) {
        final cam = await Permission.camera.request();
        if (!cam.isGranted) {
          return tr(isUrdu, 'svc_callCameraPermission');
        }
      }
    } catch (_) {
      // The permission plugin itself failed (no plugin in tests,
      // a system error on a real phone) — never crash the call.
      return tr(isUrdu, 'svc_callMicCheckFailed');
    }
    return null;
  }

  Future<String?> _openLocalMedia(
    CallType type, {
    bool isUrdu = false,
  }) async {
    try {
      final stream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': type == CallType.video
            ? {'facingMode': 'user', 'width': 640, 'height': 480}
            : false,
      });
      _localStream = stream;
      // v0.6.34 (fault #1): a video call starts on the speaker —
      // a call the user cannot hear because the phone is not at
      // their ear reads as "no audio". An audio call starts on
      // the earpiece, as usual. The in-call Speaker button still
      // toggles it either way.
      _isSpeakerOn = speakerphoneDefaultFor(type);
      if (_isSpeakerOn) {
        try {
          await Helper.setSpeakerphoneOn(true);
        } catch (_) {
          // Some devices have no speakerphone toggle — ignore.
        }
      }
      return null;
    } catch (_) {
      return tr(
        isUrdu,
        type == CallType.video
            ? 'svc_callOpenMicCamFailed'
            : 'svc_callOpenMicFailed',
      );
    }
  }

  Future<void> _closeLocalMedia() async {
    final stream = _localStream;
    _localStream = null;
    if (stream == null) return;
    try {
      for (final track in stream.getTracks()) {
        await track.stop();
      }
      await stream.dispose();
    } catch (_) {}
  }

  void toggleMute() {
    _isMuted = !_isMuted;
    final track = _localStream?.getAudioTracks().firstOrNull;
    if (track != null) track.enabled = !_isMuted;
    notifyListeners();
  }

  void toggleCamera() {
    _isCameraOff = !_isCameraOff;
    final track = _localStream?.getVideoTracks().firstOrNull;
    if (track != null) track.enabled = !_isCameraOff;
    notifyListeners();
  }

  Future<void> toggleSpeaker() async {
    _isSpeakerOn = !_isSpeakerOn;
    try {
      await Helper.setSpeakerphoneOn(_isSpeakerOn);
    } catch (_) {
      // Some devices have no speakerphone toggle — ignore.
    }
    notifyListeners();
  }

  Future<void> switchCamera() async {
    final track = _localStream?.getVideoTracks().firstOrNull;
    if (track == null) return;
    try {
      await Helper.switchCamera(track);
    } catch (_) {
      // Single-camera device — nothing to switch.
    }
  }

  // --- Helpers ---------------------------------------------------------

  DatabaseReference _callRef(CallInfo call) =>
      _root.child(FirebaseConfig.circleCallsPath(call.circleId)).child(call.id);

  @override
  void dispose() {
    _family.removeListener(_onFamilyChanged);
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _ringTimer?.cancel();
    _incomingTimeoutTimer?.cancel();
    unawaited(_ringtonePlayer.dispose());
    unawaited(_incomingController.close());
    unawaited(_closeCallLocally());
    super.dispose();
  }
}
