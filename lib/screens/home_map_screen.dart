import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/alert_notification.dart';
import '../core/alerts.dart';
import '../core/app_colors.dart';
import '../core/app_lock_service.dart';
import '../core/avatar_letter.dart';
import '../core/call_notification.dart';
import '../core/call_signaling.dart';
import '../core/chat_notification.dart';
import '../core/circle_role.dart';
import '../core/join_request.dart';
import '../core/language_service.dart';
import '../core/location_service.dart';
import '../l10n/strings.dart';
import '../core/osm_map.dart';
import '../core/protection_level.dart';
import '../core/remove_member.dart';
import '../core/viewer_position.dart';
import '../models/circle.dart';
import '../models/member.dart';
import '../screens/alerts_center_sheet.dart';
import '../screens/alerts_screen.dart';
import '../screens/call_screen.dart';
import '../screens/chat_screen.dart';
import '../screens/locks_screen.dart';
import '../screens/location_status_card.dart';
import '../screens/pin_gate_dialog.dart';
import '../screens/plan_screen.dart';
import '../screens/settings_screen.dart';
import '../services/alert_history_service.dart';
import '../services/background_location_service.dart';
import '../services/call_service.dart';
import '../services/family_service.dart';
import '../services/join_request_service.dart';
import '../services/sos_sms_service.dart';
import '../services/notification_service.dart';
import '../services/office_hours_service.dart';
import '../services/pin_service.dart';
import '../services/sms_location_service.dart';
import '../services/sync_service.dart';
import '../widgets/join_request_overlay.dart';
import '../widgets/office_hours_banner.dart';

/// Home: live map + member cards with distance (km), battery,
/// online/offline + last location. SOS button is always visible.
///
/// NOTE (v0.6.15, tiles v0.6.20): the map is flutter_map with
/// OpenStreetMap tiles — free, no API key, no card. (v0.6.19 tried
/// CARTO's light basemap; the user found it confusing, so v0.6.20
/// went back to OSM's own tiles.) Google Maps was removed because
/// the map tab was blank without a key, and the key needs Google
/// Cloud billing. Tiles need internet (offline shows no tiles; the
/// members list still works). Attribution "© OpenStreetMap
/// contributors" is shown on the map, bottom-left (licence).
///
/// v0.3: this screen also runs the location loop — every 60 s it
/// takes a GPS fix and:
/// * ONLINE + synced: publishes it to the active circle (RTDB),
///   so the other phone sees it live.
/// * OFFLINE (no data): sends it to the parent's number by SMS,
///   at most every 15 min and only when moved >= 50 m
///   (see SmsLocationService). SMS fallback needs the user's OK
///   first — the app explains why, then asks for the SMS
///   permission. Nothing is sent without that OK.
///
/// v0.6.19: the big status card shrinks to one small line exactly
/// when sharing is fully working — "always" permission AND the
/// background service running. Any problem keeps the full card
/// (with its Fix button) visible.
bool showCompactSharingCard({
  required LocationSharingState? state,
  required bool serviceRunning,
}) =>
    state == LocationSharingState.always && serviceRunning;

/// v0.6.34 — the location card is compact by default and only
/// expands when there is something to FIX (fault #6b).
///
/// Root cause: the full [LocationStatusCard] (16pt bold title +
/// explanatory body + Fix button + "Every child's phone…"
/// footer) was shown in EVERY state except always+running, and
/// [showCompactSharingCard] needed BOTH the permission AND the
/// background service — two async checks that land after the
/// first frame. So the card started big, and stayed big after
/// the user granted "always" in Settings: on resume only the
/// state was re-checked, while the service (re)start was keyed
/// to circle changes, so the service was still stopped and the
/// compact gate stayed false until an app restart or a manual
/// Refresh — the card "shrank later on its own".
/// Now the full card shows ONLY when sharing is off or
/// while-in-use (a fix is genuinely needed); every other state
/// is the one-line [locationCompactLine] below, and the service
/// is (re)started on resume (see didChangeAppLifecycleState),
/// so the line flips green as soon as sharing is established.
bool showExpandedLocationCard({required LocationSharingState? state}) =>
    state == LocationSharingState.whileInUse ||
    state == LocationSharingState.off;

/// Which one-line status the map shows when the card is compact
/// (v0.6.34) — unit-tested (test/v0634_cards_test.dart).
/// * [LocationCompactLine.sharingOn] — always + service running.
/// * [LocationCompactLine.serviceNotRunning] — always, but the
///   service has not started yet: still one line (with a refresh
///   that (re)starts it), never the full card.
/// * [LocationCompactLine.checking] — state not known yet, so the
///   map starts with a small line instead of the big card.
enum LocationCompactLine { checking, sharingOn, serviceNotRunning }

LocationCompactLine locationCompactLine({
  required LocationSharingState? state,
  required bool serviceRunning,
}) =>
    showCompactSharingCard(state: state, serviceRunning: serviceRunning)
        ? LocationCompactLine.sharingOn
        : state == LocationSharingState.always
            ? LocationCompactLine.serviceNotRunning
            : LocationCompactLine.checking;

class HomeMapScreen extends StatefulWidget {
  const HomeMapScreen({super.key});
  @override
  State<HomeMapScreen> createState() => _HomeMapScreenState();
}

class _HomeMapScreenState extends State<HomeMapScreen>
    with WidgetsBindingObserver {
  // v0.6.24: tab order is Chat, Map, Alerts, Locks, Plan,
  // Settings (the user asked for Chat first, then Map). The app
  // still OPENS on the Map (index 1) — the live family locations
  // are the home screen; Chat is one tap to the left.
  int _tab = 1;

  // Map camera fallback — Lahore, in lib/core/osm_map.dart
  // (osmMapFallbackLat/osmMapFallbackLon). It is the initial camera
  // ONLY, before GPS answers. NEVER used for a distance (v0.6.14:
  // distances were measured from this hardcoded Lahore point on
  // every phone, so a user in Jahanian saw everyone as
  // "295.4 km away"). Distances use [_viewerPosition] instead.

  // THIS phone's own position, resolved live (v0.6.14): the
  // foreground loop's fresh fix, else the last known fix, else my
  // own published member entry. Null = unknown — member rows show
  // '—' until it is known, never a made-up number.
  ViewerPosition? _viewerPosition;

  // v0.6.15: OpenStreetMap camera controller — follow-me button,
  // member-card tap-to-centre, and the one-time centre on the
  // first viewer fix. [_mapReady] is set by onMapReady; moves
  // before the map mounts are skipped, never forced.
  final _mapController = MapController();
  bool _mapReady = false;

  static const _smsAskedKey = 'sms_fallback_asked';
  static const _smsEnabledKey = 'sms_fallback_enabled';
  static const _batteryOptAskedKey = 'battery_opt_asked';

  // v0.6.4: background location sharing state on THIS phone
  // (null = still checking) + whether the foreground service is
  // running. Shown in the status card at the top of the Map tab.
  LocationSharingState? _sharingState;
  bool _serviceRunning = false;

  // v0.6.19: fullscreen map (tap the map to enlarge it) + the
  // members list collapsed by default, so the map gets most of the
  // screen instead of the status card + list squeezing it.
  bool _mapFullscreen = false;
  bool _membersExpanded = false;
  // v0.6.21: guard so a ringing call opens the call screen once
  // (the incoming stream + the notification tap can both fire).
  bool _callScreenOpen = false;

  // v0.6.35: the role the parent picked per pending join request,
  // keyed by joinRequestKey. Defaults to the request's proposed
  // role ('child' when the request carries none). Dropped when
  // the request is decided, so a re-request starts from the
  // proposal again, not from the last decision.
  final Map<String, String> _joinRoles = {};

  // v0.6.9: the parent's Location Lock for ME (from my locks node
  // — see _ensureLockSubscription). When it is on and sharing is
  // not "always", the status card says the parent locked it, so
  // the child sees they must turn sharing back on. Admins never
  // enforce their own locks, so this stays false on a parent phone.
  bool _myLocationLocked = false;

  // v0.6.4: which circle+user the background service was last
  // (re)started for — re-run only when the circle changes, so a
  // provider rebuild does not re-check permissions every frame.
  String? _bgSharingKey;

  Timer? _locationTimer;
  StreamSubscription<bool>? _offlineSub;
  StreamSubscription<SmsLocation>? _smsSub;
  bool _iAmOffline = false;
  bool _smsFallbackOn = false;

  // Bottom padding of the members list, so the floating SOS button
  // can NEVER cover the last member row (v0.6.1: it used to cover
  // Ammi's row). FAB height 56 + 16 bottom margin + 16 spare = 88.
  // With this padding the last row scrolls fully clear of the
  // button on any screen height.
  static const double membersListBottomPadding = 88;

  // v0.6.3: which circle+user the child-side lock subscription is
  // running for. Home is the landing screen after every login, so
  // this (not the Locks tab) is where lock enforcement starts.
  String? _lockSubscribedFor;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _afterFirstFrame();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The active circle can change after Home is already mounted
    // (fresh sign-in / circle switch) — re-check the subscription.
    _ensureLockSubscription();
    // v0.6.30: same for join requests — the parent of the active
    // circle must see a child's request the moment it arrives.
    _ensureJoinRequestSubscription();
    // v0.6.4: same for background location — a circle switch
    // restarts the service so it publishes to the new circle.
    _ensureBackgroundSharingForCurrentCircle();
  }

  /// Join requests (v0.6.30): the parent of the active circle
  /// live-watches its requests, wrong-PIN requests are auto-denied
  /// at once (so the child gets a fast answer), and pending counts
  /// in OTHER circles I parent are fetched too, so a request there
  /// is still visible. Fail closed like the lock subscription:
  /// unknown admin status watches nothing.
  void _ensureJoinRequestSubscription() {
    if (!mounted) return;
    final sync = context.read<SyncService>();
    if (!sync.isAvailable || sync.activeCircleId == null) return;
    if (sync.activeCircle?.isAdmin != true) return;
    final circleId = sync.activeCircleId!;
    final joinRequests = context.read<JoinRequestService>();
    final pin = context.read<PinService>();
    joinRequests.watchCircleRequests(circleId);
    unawaited(joinRequests.verifyPendingRequests(circleId, pin.pinHash));
    final adminCircles = sync.myCircles.where((c) => c.isAdmin).toList();
    unawaited(joinRequests.refreshAllPending(adminCircles));
  }

  /// Child-side lock enforcement (v0.6.3): subscribe to MY locks
  /// and hand them to native code. Before this, the ONLY subscriber
  /// was LocksScreen — so if the child never opened the Locks tab,
  /// applyLocks never ran and the native service had no rules.
  /// Admins never enforce their own locks; the parent's phone only
  /// publishes them. Idempotent: keyed on circle+user, so a
  /// rebuild or a second call does not double-subscribe.
  /// v0.6.35: ONLY a child subscribes — a member/elderly phone
  /// never subscribes to its locks node at all, so a list
  /// published by an older app version is never applied here
  /// (same gate as the Locks screen).
  void _ensureLockSubscription() {
    if (!mounted) return;
    final sync = context.read<SyncService>();
    if (!sync.isAvailable || sync.activeCircleId == null || sync.uid == null) {
      return;
    }
    if (sync.activeCircle?.isAdmin == true) {
      // v0.6.28: WIPE any lock list the buggy Locks screen applied
      // on this (parent) phone before the fix — on EVERY visit,
      // not once per key. v0.6.26 wiped once, but a stale list
      // applied AFTER the wipe (by the old `?? false` holes) then
      // stayed forever. For the admin of the active circle the
      // local list must always be empty; a phone that is a child
      // in ANOTHER circle gets its own locks back when that circle
      // becomes active (the non-admin branch below).
      AppLockService.applyLocks([]);
      return;
    }
    // v0.6.28 (FAIL CLOSED): admin status unknown (circle still
    // loading) is NOT "not admin" — do nothing until it is known.
    // Treating unknown as a child applied the parent's own locks
    // on their own phone (reported again 27 Nov 2026, after
    // installing v0.6.27).
    if (sync.activeCircle?.isAdmin != false) return;
    // v0.6.35: ONLY a child enforces locks — same gate as the
    // Locks screen. A member/elderly phone never subscribes to
    // its locks node at all, so a list published by an older app
    // version is never applied on this phone.
    if (!AppLockService.isLockableRole(sync.activeCircle?.role)) return;
    final key = '${sync.activeCircleId}|${sync.uid}';
    if (_lockSubscribedFor == key) return;
    _lockSubscribedFor = key;
    final circleId = sync.activeCircleId!;
    final uid = sync.uid!;
    // Apply the current list at once — do not wait for the first
    // remote event (e.g. after an app restart).
    sync.getLocksOnce(circleId, uid).then((settings) {
      final apps = settings?.apps ?? const [];
      // v0.6.35: role-gated — a no-op unless this phone is still
      // a child in the active circle when the list arrives.
      if (apps.isNotEmpty) {
        AppLockService.applyLocksForRole(
          apps,
          role: sync.activeCircle?.role,
        );
      }
      // v0.6.9: the parent's Location Lock for me — the status card
      // shows it (below), so the child sees the lock is on.
      if (mounted) {
        setState(() => _myLocationLocked = settings?.locationLocked ?? false);
      }
    });
    sync.subscribeLocks(circleId, uid, (incoming) {
      // v0.6.35: role-gated (see above) — if my role flipped to
      // member/elderly after subscribing, a later event is
      // ignored instead of enforced.
      AppLockService.applyLocksForRole(
        incoming.apps,
        role: sync.activeCircle?.role,
      );
      if (mounted) {
        setState(() => _myLocationLocked = incoming.locationLocked);
      }
    });
  }

  /// Background location (v0.6.4): re-check the sharing state +
  /// service state shown in the status card.
  Future<void> _checkSharingState() async {
    final state = await LocationService().sharingState();
    final running = await BackgroundLocationService.isRunning;
    if (mounted) {
      setState(() {
        _sharingState = state;
        _serviceRunning = running;
      });
    }
  }

  /// Background location (v0.6.4): (re)start or stop the
  /// foreground service for the CURRENT circle only. Keyed on
  /// circle+user so a rebuild does not re-check permissions every
  /// time — a circle switch is the only thing that re-runs it.
  void _ensureBackgroundSharingForCurrentCircle() {
    if (!mounted) return;
    final sync = context.read<SyncService>();
    final key = sync.isAvailable && sync.activeCircleId != null
        ? '${sync.activeCircleId}|${sync.uid}'
        : null;
    if (key == null) {
      if (_bgSharingKey != null) {
        _bgSharingKey = null;
        unawaited(BackgroundLocationService.stop());
      }
      return;
    }
    if (key == _bgSharingKey) return;
    _bgSharingKey = key;
    unawaited(_ensureBackgroundSharing());
  }

  /// Start (or stop) the background service for the current login,
  /// then update the card. The service runs only with "Allow all
  /// the time" — with while-in-use/off it is stopped, never left
  /// running uselessly with a permanent notification.
  Future<void> _ensureBackgroundSharing() async {
    if (!mounted) return;
    final sync = context.read<SyncService>();
    final family = context.read<FamilyService>();
    // Android 13+: the service's permanent notification needs the
    // notification permission. Best effort — sharing starts either
    // way (see LocationService.ensureNotificationPermission).
    await LocationService().ensureNotificationPermission();
    final running = await BackgroundLocationService.ensureRunning(
      sync: sync,
      displayName: family.myMember?.name ?? 'Me',
    );
    if (mounted) setState(() => _serviceRunning = running);
    if (running) await _maybeAskBatteryOptimization();
  }

  /// Ask ONCE about the battery-optimization exemption (a phone
  /// that silently kills the background service is worse than one
  /// dialog). Only asked when the service is actually running.
  Future<void> _maybeAskBatteryOptimization() async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_batteryOptAskedKey) ?? false) return;
    if (!mounted) return;
    await prefs.setBool(_batteryOptAskedKey, true);
    if (!mounted) return;
    final turnOff = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('scr_homeKeepSharingTitle')),
        content: Text(t('scr_homeKeepSharingBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('scr_homeNotNow')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('scr_homeTurnOff')),
          ),
        ],
      ),
    );
    if (turnOff == true && mounted) {
      await LocationService().requestBatteryOptimizationExemption();
    }
  }

  /// The "Turn on always" fix flow from the status card.
  ///
  /// 1. No permission at all -> ask for while-in-use first (the
  ///    system dialog can grant that much).
  /// 2. While-in-use -> show the plain-words reason FIRST (Play
  ///    Store rule), then open the app's Settings page, where the
  ///    user picks "Allow all the time". On Android 11+ no dialog
  ///    can grant it — Settings is the only way.
  /// 3. Already "always" -> just make sure the service is running.
  /// Coming back from Settings is a resume, and
  /// didChangeAppLifecycleState re-checks the state + starts the
  /// service then.
  Future<void> _fixLocationSharing() async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final loc = LocationService();
    var state = await loc.sharingState();
    if (state == LocationSharingState.off) {
      final p = await loc.ensureWhileInUse();
      state = locationStateFromPermission(p);
      if (state == LocationSharingState.off) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(t('scr_homeLocationPermissionNeeded')),
          ),
        );
        return;
      }
    }
    if (state == LocationSharingState.whileInUse) {
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(t('scr_homeShareClosedTitle')),
          content: Text(t('scr_homeShareClosedBody')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(t('scr_homeNotNow')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(t('scr_homeOpenSettings')),
            ),
          ],
        ),
      );
      if (go == true && mounted) await loc.openAppSettings();
      return;
    }
    await _ensureBackgroundSharing();
    await _checkSharingState();
  }

  Future<void> _afterFirstFrame() async {
    if (!mounted) return;
    final family = context.read<FamilyService>();
    // Demo family only when NOT synced — in synced mode the
    // members come from the circle (RTDB).
    if (!family.isSynced) family.seedDemoFamily();

    final sms = context.read<SmsLocationService>();
    final prefs = await SharedPreferences.getInstance();
    _smsFallbackOn = prefs.getBool(_smsEnabledKey) ?? false;

    // Incoming SMS locations (parent side): live + pending.
    sms.startListening();
    _smsSub = sms.incoming.listen(_applySmsLocation);
    for (final loc in await sms.fetchPendingSms()) {
      _applySmsLocation(loc);
    }
    _offlineSub = sms.onOfflineChanged.listen((offline) async {
      if (!mounted) return;
      setState(() => _iAmOffline = offline);
      if (offline) await _maybeAskSmsPermission();
    });
    _iAmOffline = await sms.isOffline;
    if (_iAmOffline) await _maybeAskSmsPermission();
    if (mounted) setState(() {});

    // FCM foreground pushes + RTDB circle events (SOS from family).
    if (mounted) {
      final notifications = context.read<NotificationService>();
      notifications.messages.listen((msg) {
        if (!mounted) return;
        final title = msg.notification?.title ??
            tr(context.read<LanguageService>().isUrdu,
                'scr_homeAlertFallback');
        final body = msg.notification?.body ?? '';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$title${body.isEmpty ? '' : ' — $body'}')),
        );
      });
      // v0.6.10: tapping an alert notification opens the Alerts tab.
      // v0.6.11: tapping a chat notification opens the Chat tab.
      // A tap that arrived before Home was listening (cold start)
      // is drained from the pending slot once, below.
      notifications.tapRequests.listen((payload) {
        if (!mounted) return;
        if (payload == AlertNotifications.tapPayload) {
          setState(() => _tab = 2);
        }
        if (payload == ChatNotifications.tapPayload) {
          setState(() => _tab = 0);
        }
      });
      final pendingTap = notifications.takePendingTap();
      if (pendingTap == AlertNotifications.tapPayload) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _tab = 2);
        });
      }
      if (pendingTap == ChatNotifications.tapPayload) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _tab = 0);
        });
      }
      // v0.6.21: incoming calls — a ringing call for me opens
      // the call screen; tapping the call notification (or a
      // cold-start tap) does the same.
      final calls = context.read<CallService>();
      calls.incomingCalls.listen((_) {
        if (!mounted) return;
        _openIncomingCall();
      });
      notifications.tapRequests.listen((payload) {
        if (!mounted) return;
        if (CallNotifications.callIdFromPayload(payload) != null) {
          _openIncomingCall();
        }
      });
      if (CallNotifications.callIdFromPayload(pendingTap ?? '') != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _openIncomingCall();
        });
      }
      family.circleEvents.listen((event) {
        if (!mounted) return;
        // v0.6.10: ring LOUD on top of the red banner — an SOS must
        // be heard without staring at the screen. Deduped against
        // the FCM path in NotificationService (same alert rings
        // once). The SnackBar stays as the in-app visual.
        unawaited(notifications.showAlertFromEvent(event));
        // v0.6.9: plain words, not raw type names — a parent
        // reading "internetOff" would not know what it means.
        final evUrdu = context.read<LanguageService>().isUrdu;
        String evTf(String key, [Map<String, Object> args = const {}]) =>
            trf(evUrdu, key, args);
        final label = switch (event.type) {
          'sos' => evTf('scr_homeEventSos', {'name': event.fromName}),
          'internetOff' => evTf('scr_homeEventInternetOff',
              {'name': event.fromName}),
          'locationOff' => evTf('scr_homeEventLocationOff',
              {'name': event.fromName}),
          'lowBattery' =>
            evTf('scr_homeEventLowBattery', {'name': event.fromName}),
          'phoneOff' =>
            evTf('scr_homeEventPhoneOff', {'name': event.fromName}),
          _ => evTf('scr_homeEventOther', {
              'name': event.fromName,
              'type': event.type,
            }),
        };
        // v0.6.41: the SnackBar lives exactly as long as the bell
        // (4 s) and carries a STOP action — once you have heard
        // the SOS, one tap silences the bell instead of waiting
        // it out (also the safety net if the bell ever misbehaves
        // again). The bell itself is receiver-side and identical
        // on every phone — same 4-second hard cap — so parent
        // and child hear the same 4 seconds.
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(label),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 4),
            action: SnackBarAction(
              label: tr(evUrdu, 'scr_homeStopBell'),
              onPressed: () {
                unawaited(notifications.stopAlertBell());
              },
            ),
          ),
        );
      });
      // v0.6.11: family chat notifications — a new message from
      // another member rings on the normal chat channel (sender
      // name + preview, like WhatsApp). Own messages are already
      // filtered in FamilyService; the open-chat suppression lives
      // in NotificationService (ChatScreen sets openChatCircleId).
      family.newChatMessages.listen((msg) {
        if (!mounted) return;
        final circleId = family.activeCircleId;
        if (circleId == null) return;
        unawaited(
          notifications.showChatMessage(msg, circleId: circleId),
        );
      });
    }

    // Location loop: every 60 s (matches the 50 m / 60 s throttle).
    _locationTimer =
        Timer.periodic(const Duration(seconds: 60), (_) => _publishCycle());
    _publishCycle();

    // Child-side App Lock enforcement (v0.6.3) — see
    // _ensureLockSubscription: Home is the landing screen, so locks
    // are applied at startup and on every remote change, even if
    // the child never opens the Locks tab.
    _ensureLockSubscription();

    // Background location (v0.6.4): show the sharing state on this
    // phone and keep the foreground service in the right state.
    // Before v0.6.4 the app only fetched location while the Map
    // screen was open, so members went stale the moment the app
    // went to background.
    _checkSharingState();
    _ensureBackgroundSharingForCurrentCircle();
  }

  void _applySmsLocation(SmsLocation loc) {
    if (!mounted) return;
    final isUrdu = context.read<LanguageService>().isUrdu;
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final family = context.read<FamilyService>();
    final applied = family.applySmsLocation(loc.from, loc.lat, loc.lon, loc.at);
    if (applied) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            tf('scr_homeSmsLocation', {
              'name': loc.from,
              'time': _fmtTime(loc.at),
            }),
          ),
        ),
      );
    }
  }

  /// Plain-language explanation BEFORE the SMS permission is
  /// asked (first time the phone goes offline). Nothing is sent
  /// unless the user taps "Turn on".
  Future<void> _maybeAskSmsPermission() async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_smsAskedKey) ?? false) return;
    if (!mounted) return;
    await prefs.setBool(_smsAskedKey, true);
    if (!mounted) return;
    final enable = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('scr_homeNoInternetSmsTitle')),
        content: Text(t('scr_homeNoInternetSmsBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('scr_homeNotNow')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('scr_homeTurnOn')),
          ),
        ],
      ),
    );
    if (enable != true || !mounted) return;
    final granted =
        await context.read<SmsLocationService>().ensureSmsPermission();
    final prefs2 = await SharedPreferences.getInstance();
    await prefs2.setBool(_smsEnabledKey, granted);
    if (mounted) setState(() => _smsFallbackOn = granted);
    if (!granted && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(t('scr_homeSmsPermissionDenied')),
        ),
      );
    }
  }

  Future<void> _publishCycle() async {
    if (!mounted) return;
    final family = context.read<FamilyService>();
    final sms = context.read<SmsLocationService>();
    final loc = LocationService();
    final fix = await loc.currentFix();
    // The battery is read on EVERY cycle, even when there is no
    // new fix: it is published on its own schedule (v0.6.6) and
    // must not be dropped together with a missing/throttled fix.
    int battery = -1;
    try {
      battery = await Battery().batteryLevel;
    } catch (_) {
      battery = -1;
    }
    if (!mounted) return;
    // v0.6.14: feed the fix into the viewer position, so member
    // distances are measured from THIS phone, not from Lahore.
    // Runs on every cycle, online or offline — the viewer position
    // is local and never needs data.
    await _refreshViewerPosition(fix: fix);
    final offline = await sms.isOffline;
    if (mounted) setState(() => _iAmOffline = offline);
    if (!mounted) return;
    // v0.6.37: the office circle is closed (or I have not
    // consented to its current hours) — STOP COLLECTING, not
    // just hiding: no RTDB publish, no SMS fallback, no battery
    // publish. The head sees no pin at all, and no stale pin is
    // left behind (my member node simply stops updating). My own
    // viewer position (local display) is unaffected. A family
    // circle is never paused by this.
    if (!context.read<OfficeHoursService>().shouldPublishMyLocation()) return;
    if (offline) {
      if (fix == null) return;
      // No data: SMS fallback (only when the user turned it on).
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool(_smsEnabledKey) ?? false)) return;
      await sms.sendOfflineLocationIfNeeded(
        parentPhones: family.parentPhones,
        lat: fix.latitude,
        lon: fix.longitude,
        at: fix.timestamp,
      );
      return;
    }
    // Online: no GPS fix right now, but the battery is still
    // readable — share it on its own schedule (v0.6.6) instead of
    // dropping it with the missing fix.
    if (fix == null) {
      await family.publishSelfBattery(battery);
      return;
    }
    // Online: publish to the circle (no-op in demo mode).
    await family.publishSelfLocation(fix.latitude, fix.longitude, battery);
  }

  /// Resolve THIS phone's position for the member distances
  /// (v0.6.14): a fresh fix wins; with no fix, keep the live one
  /// we already have; with none yet, fall back to the last known
  /// fix, then to my own published member entry. Never Lahore.
  Future<void> _refreshViewerPosition({Position? fix}) async {
    if (!mounted) return;
    if (fix != null) {
      final hadViewer = _viewerPosition != null;
      setState(
        () => _viewerPosition = resolveViewerPosition(liveFix: fix),
      );
      // v0.6.15: first fix — centre the map on where I really am.
      // Before this the camera stayed on the Lahore fallback until
      // the user dragged it. Once only: later fixes never yank
      // the camera while the user is looking at a member.
      if (!hadViewer) _centreOnViewer();
      return;
    }
    if (_viewerPosition != null) return;
    final family = context.read<FamilyService>();
    final last = await LocationService().lastKnown();
    if (!mounted) return;
    setState(
      () => _viewerPosition = resolveViewerPosition(
        lastKnown: last,
        myMember: family.myMember,
      ),
    );
    if (_viewerPosition != null) _centreOnViewer();
  }

  /// Move the map camera. Skipped (never forced) before the map is
  /// mounted — the controller has no map to move yet.
  void _moveCamera(LatLng point, double zoom) {
    if (!_mapReady || !mounted) return;
    try {
      _mapController.move(point, zoom);
    } catch (_) {
      // A move on a disposed/unmounted controller is a no-op for
      // the user — the map simply stays where it is.
    }
  }

  /// Follow-me: centre on THIS phone's live position. With no
  /// viewer position yet, take a fresh fix first.
  Future<void> _centreOnViewer() async {
    final viewer = _viewerPosition;
    if (viewer != null) {
      _moveCamera(LatLng(viewer.lat, viewer.lon), 14);
      return;
    }
    final fix = await LocationService().currentFix();
    if (!mounted) return;
    if (fix != null) {
      setState(
        () => _viewerPosition = resolveViewerPosition(liveFix: fix),
      );
      _moveCamera(LatLng(fix.latitude, fix.longitude), 14);
      return;
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr(
            context.read<LanguageService>().isUrdu,
            'scr_homeLocationUnknown',
          )),
        ),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Pick up SMS locations that arrived while the app was closed.
      final sms = context.read<SmsLocationService>();
      sms.fetchPendingSms().then((pending) {
        for (final loc in pending) {
          _applySmsLocation(loc);
        }
      });
      // v0.6.4: the user may have just come back from Settings
      // ("Allow all the time") — re-check the sharing state and
      // start the background service if it is now allowed.
      // v0.6.34: (re)start the service itself on resume, not
      // only via the keyed wrapper — that wrapper returns early
      // when the circle is unchanged, so after granting "always"
      // the service was never started and the status card stayed
      // big until an app restart or a manual Refresh. (Re)starting
      // here is safe: ensureRunning returns at once when the
      // service is already running for this circle.
      _checkSharingState();
      unawaited(_ensureBackgroundSharing());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _mapController.dispose();
    _locationTimer?.cancel();
    _offlineSub?.cancel();
    _smsSub?.cancel();
    super.dispose();
  }

  /// One marker per member WITH a location (v0.6.15, flutter_map).
  /// Same rule as the old Google markers: members with no location
  /// get no marker. Tap a marker to centre the map on that member.
  /// My own member row IS my position — there is no separate blue
  /// dot (Google's myLocationEnabled); the follow-me button centres
  /// on it.
  List<Marker> _markers(List<Member> members) => [
        for (final d in osmMarkersFor(members))
          Marker(
            point: d.point,
            width: 44,
            height: 44,
            child: GestureDetector(
              onTap: () => _moveCamera(d.point, 14),
              child: CircleAvatar(
                backgroundColor: d.isOnline ? Colors.green : Colors.grey,
                child: Text(
                  avatarLetter(d.name),
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            ),
          ),
      ];

  static String _fmtTime(DateTime? t) {
    if (t == null) return '—';
    final h = t.hour.toString().padLeft(2, '0');
    final m = t.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  /// Build ONLY the selected tab (v0.6.7). Before this, `build()`
  /// called `_mapTab(members)` on EVERY build — constructing the
  /// FlutterMap widget, computing all markers and building every
  /// member card — even while the user was on Chat, Locks or
  /// Settings. The map platform view was never mounted for other
  /// tabs, but the widget subtree + marker work was wasted on
  /// every setState. The selected tab renders exactly as before.
  Widget _pageFor(int tab, List<Member> members, bool smsSosOn) {
    // v0.6.24 order: 0 Chat, 1 Map, 2 Alerts, 3 Locks, 4 Plan,
    // 5 Settings (default).
    switch (tab) {
      case 0:
        return const ChatScreen();
      case 1:
        return _mapTab(members, smsSosOn);
      case 2:
        return const AlertsScreen();
      case 3:
        return const LocksScreen();
      case 4:
        return const PlanScreen();
      default:
        return const SettingsScreen();
    }
  }

  @override
  Widget build(BuildContext context) {
    final lang = context.watch<LanguageService>();
    String t(String key) => tr(lang.isUrdu, key);
    final family = context.watch<FamilyService>();
    final members = family.members;
    // v0.6.35 part 4: the active circle + my role in it, in the
    // AppBar — always obvious which circle is open and what I am
    // in it (admin of one circle, child in another).
    final activeCircle = context.watch<SyncService>().activeCircle;
    final activeRoleText = activeCircle == null
        ? null
        : activeCircleRoleText(
            circleName: activeCircle.name,
            role: activeCircle.role,
            isUrdu: lang.isUrdu,
          );
    // v0.6.30: pending join requests across all circles I parent
    // — the AppBar badge jumps to the Map tab, where the card
    // with Allow / Deny lives.
    final joinRequests = context.watch<JoinRequestService>();
    final totalPending =
        joinRequests.pendingByCircle.values.fold(0, (a, b) => a + b);
    // v0.6.18: the separate SMS SOS button shows only when the
    // parent turned the "SOS by SMS" alert ON (default OFF).
    final smsSosOn = family.myMember?.alerts[AlertType.sosSms] ?? false;
    return Scaffold(
      appBar: AppBar(
        // v0.6.40 Bold Sunset: gradient header, white title/icons.
        flexibleSpace: Container(
          decoration:
              const BoxDecoration(gradient: AppColors.sunsetGradient),
        ),
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: activeRoleText == null
            ? const Text('ApnaCircle')
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('ApnaCircle'),
                  Text(
                    activeRoleText,
                    style: const TextStyle(fontSize: 12),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
        actions: [
          if (totalPending > 0)
            Badge(
              label: Text('$totalPending'),
              child: IconButton(
                icon: const Icon(Icons.person_add),
                tooltip: t('scr_homeJoinRequestsTooltip'),
                onPressed: () => setState(() => _tab = 1),
              ),
            ),
          // v0.6.21: the alerts bell — the badge is the TOTAL
          // unread SOS/alerts for the whole family. Tap it for
          // the centre: every member separately, with their own
          // count and what each alert was, with its time.
          _AlertsBell(onTap: _showAlertsCenter),
          // v0.6.29: the call button opens a member LIST — tap a
          // name to call that person directly. (v0.6.21's dialog
          // kept its Audio/Video buttons GREYED OUT until a member
          // was ticked, so tapping them did nothing — that is why
          // the button felt dead. The list below has no ticking.)
          IconButton(
            icon: const Icon(Icons.group_add),
            tooltip: t('scr_homeCallTooltip'),
            onPressed: () => _showCallSheet(members),
          ),
        ],
      ),
      body: _pageFor(_tab, members, smsSosOn),
      // v0.6.24: the SOS buttons live on the Map tab, which is
      // now index 1 (Chat is 0).
      floatingActionButton: _tab == 1 && !_mapFullscreen
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // v0.6.18: a SEPARATE SMS SOS button — only when the
                // parent turned the "SOS by SMS" alert ON (default
                // OFF). Orange, above the normal SOS button, so the
                // two can never be confused; it asks first (see
                // _sendSmsSos) because every press costs money.
                if (smsSosOn)
                  FloatingActionButton.extended(
                    heroTag: 'sms_sos',
                    onPressed: () => _sendSmsSos(context),
                    backgroundColor: Colors.orange,
                    icon: const Icon(Icons.sms),
                    label: const Text('SMS SOS'),
                  ),
                if (smsSosOn) const SizedBox(height: 12),
                FloatingActionButton.extended(
                  heroTag: 'sos',
                  onPressed: () => _sendSos(context),
                  backgroundColor: Colors.red,
                  // v0.6.1: was Icons.sos — that icon IS the letters "SOS",
                  // so next to the "SOS" label the button read "SOS SOS".
                  // Icons.emergency is a siren glyph, so the label "SOS"
                  // now appears exactly once.
                  icon: const Icon(Icons.emergency),
                  label: Text(t('sos')),
                ),
              ],
            )
          : null,
      bottomNavigationBar: _mapFullscreen
          ? null
          : BottomNavigationBar(
              currentIndex: _tab,
              type: BottomNavigationBarType.fixed,
              // v0.6.40 Bold Sunset: each tab's selected icon gets
              // its own section colour (Chat pink, Map purple,
              // Alerts orange, Locks violet, Plan amber, Settings
              // plum). The label follows the global selected colour
              // (purple) — BottomNavigationBar has no per-item
              // label colour.
              selectedItemColor: AppColors.purple,
              unselectedItemColor: Colors.grey,
              onTap: (i) => setState(() => _tab = i),
              items: [
                // v0.6.24 order: Chat first, then Map, then the
                // rest as before.
                BottomNavigationBarItem(
                    icon: const Icon(Icons.chat),
                    activeIcon:
                        const Icon(Icons.chat, color: AppColors.pink),
                    label: t('chat')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.map),
                    activeIcon:
                        const Icon(Icons.map, color: AppColors.purple),
                    label: t('map')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.notifications),
                    activeIcon: const Icon(Icons.notifications,
                        color: AppColors.orange),
                    label: t('alerts')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.lock),
                    activeIcon:
                        const Icon(Icons.lock, color: AppColors.violet),
                    label: t('locks')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.star),
                    activeIcon:
                        const Icon(Icons.star, color: AppColors.amber),
                    label: t('scr_navPlan')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.settings),
                    activeIcon: const Icon(Icons.settings,
                        color: AppColors.plum),
                    label: t('settings')),
              ],
            ),
    );
  }

  /// Join requests card (v0.6.30): shows on the Map tab for the
  /// parent of the active circle, the moment a child asks to join.
  /// Each request shows who is asking + whether the parent PIN
  /// they typed matched; Allow adds them, Deny keeps them out
  /// (they can retry). Requests in OTHER circles I parent are
  /// listed as a line, so nothing hides behind a circle switch.
  Widget _joinRequestsCard() {
    final lang = context.watch<LanguageService>();
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(lang.isUrdu, key, args);
    final joinRequests = context.watch<JoinRequestService>();
    final sync = context.watch<SyncService>();
    final pin = context.watch<PinService>();
    if (sync.activeCircle?.isAdmin != true) return const SizedBox.shrink();
    final pending = joinRequests.pendingRequests;
    final otherPending = joinRequests.pendingByCircle.entries
        .where((e) => e.key != sync.activeCircleId && e.value > 0)
        .toList();
    if (pending.isEmpty && otherPending.isEmpty) {
      return const SizedBox.shrink();
    }
    return Card(
      color: Colors.orange.shade50,
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              pending.length == 1
                  ? tf('scr_homeJoinOneChild')
                  : tf('scr_homeJoinChildren',
                      {'count': pending.length}),
              style:
                  const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
            for (final req in pending) ...[
              const SizedBox(height: 8),
              _joinRequestRow(req, pin.pinHash),
            ],
            for (final e in otherPending) ...[
              const SizedBox(height: 8),
              // v0.6.34 fault #9: this line used to do nothing when
              // tapped. Tapping it now switches to that circle, so
              // its requests show here with working Allow/Deny.
              InkWell(
                onTap: () => sync.setActiveCircle(e.key),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        e.value == 1
                            ? tf('scr_homeOtherCircleRequestOne', {
                                'name': sync.myCircles
                                    .firstWhere(
                                      (c) => c.id == e.key,
                                      orElse: () => CircleInfo(
                                        id: e.key,
                                        name: 'Family',
                                      ),
                                    )
                                    .name,
                              })
                            : tf('scr_homeOtherCircleRequests', {
                                'name': sync.myCircles
                                    .firstWhere(
                                      (c) => c.id == e.key,
                                      orElse: () => CircleInfo(
                                        id: e.key,
                                        name: 'Family',
                                      ),
                                    )
                                    .name,
                                'count': e.value,
                              }),
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    const Icon(Icons.chevron_right, size: 18),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _joinRequestRow(JoinRequest req, String? pinHash) {
    final lang = context.watch<LanguageService>();
    final isUrdu = lang.isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final matches = JoinRequestService.pinMatches(req, pinHash);
    final mins = DateTime.now()
        .difference(DateTime.fromMillisecondsSinceEpoch(req.requestedAtMs))
        .inMinutes;
    final when = mins < 1
        ? t('scr_homeJustNow')
        : mins < 60
            ? tf('scr_homeMinsAgo', {'mins': mins})
            : tf('scr_homeHoursAgo', {'hours': mins ~/ 60});
    // v0.6.35: the role the parent picked for THIS request —
    // starts at the joiner's proposed role.
    final reqKey = joinRequestKey(req);
    final role = _joinRoles[reqKey] ?? joinRequestProposedRole(req);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.person_add, color: Colors.orange),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${req.name} (${req.phone}) — $when',
                style: const TextStyle(fontSize: 15),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          pinHash == null
              ? t('scr_homePinNotVerified')
              : matches
                  ? t('scr_homePinCorrect')
                  : t('scr_homePinWrong'),
          style: TextStyle(
            fontSize: 13,
            color: pinHash != null && !matches ? Colors.red : Colors.grey,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          tf('join_role_proposed', {
            'role': joinRoleDisplayName(
              isUrdu,
              joinRequestProposedRole(req),
            ),
          }),
          style: const TextStyle(fontSize: 13),
        ),
        const SizedBox(height: 4),
        JoinRolePicker(
          isUrdu: isUrdu,
          role: role,
          onChanged: (v) => setState(() => _joinRoles[reqKey] = v),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            FilledButton(
              onPressed: () =>
                  _decideJoinRequest(req, allow: true, role: role),
              style: FilledButton.styleFrom(backgroundColor: Colors.green),
              child: Text(t('allowPermissions')),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              onPressed: () => _decideJoinRequest(req, allow: false),
              child: Text(t('scr_homeDeny')),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _decideJoinRequest(
    JoinRequest req, {
    required bool allow,
    String role = 'child',
  }) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final joinRequests = context.read<JoinRequestService>();
    final pin = context.read<PinService>();
    if (allow &&
        pin.pinHash != null &&
        !JoinRequestService.pinMatches(req, pin.pinHash)) {
      // Wrong PIN typed — confirm before allowing anyway.
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(t('scr_homeWrongCodeTitle')),
          content: Text(tf('scr_homeWrongCodeBody', {'name': req.name})),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(t('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(t('scr_homeAllowAnyway')),
            ),
          ],
        ),
      );
      if (go != true || !mounted) return;
    }
    final ok = allow
        ? await joinRequests.approve(req.circleId, req.uid, role: role)
        : await joinRequests.deny(req.circleId, req.uid);
    // v0.6.35: drop this request's picked role — a re-request
    // starts from its own proposal again.
    if (ok) _joinRoles.remove(joinRequestKey(req));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? (allow
                  ? tf('scr_homeAllowed', {'name': req.name})
                  : tf('scr_homeDenied', {'name': req.name}))
              : t('scr_homeDecisionFailed'),
        ),
      ),
    );
  }

  Widget _mapTab(List<Member> members, bool smsSosOn) {
    final lang = context.watch<LanguageService>();
    String t(String key) => tr(lang.isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(lang.isUrdu, key, args);
    // v0.6.37: the head's Map hides workers who are not monitored
    // right now — the office is closed, or they never accepted /
    // declined the current hours. No pin, no card, and (because
    // their phone also stopped uploading) no stale location.
    // Family circles and the head themself are always shown.
    final office = context.watch<OfficeHoursService>();
    final visibleMembers =
        members.where((m) => office.shouldMonitor(m)).toList();
    // v0.6.34: the full card shows ONLY when sharing needs a
    // fix (off / while-in-use). Every other state — still
    // checking, sharing on, or "always" with the service not
    // running yet — is one compact line, so the map starts small
    // and shrinks to the green line the moment sharing is
    // established instead of waiting for both async checks.
    final Widget statusWidget;
    if (showExpandedLocationCard(state: _sharingState)) {
      statusWidget = Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
        child: LocationStatusCard(
          state: _sharingState,
          serviceRunning: _serviceRunning,
          locationLocked: _myLocationLocked,
          onFix: _fixLocationSharing,
          onRefresh: () {
            unawaited(_checkSharingState());
            unawaited(_ensureBackgroundSharing());
          },
        ),
      );
    } else {
      final line = locationCompactLine(
        state: _sharingState,
        serviceRunning: _serviceRunning,
      );
      final isOn = line == LocationCompactLine.sharingOn;
      final isWaiting = line == LocationCompactLine.serviceNotRunning;
      statusWidget = Container(
        width: double.infinity,
        color: isOn
            ? Colors.green.shade50
            : isWaiting
                ? Colors.amber.shade50
                : Colors.grey.shade100,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            Icon(
              isOn
                  ? Icons.check_circle
                  : isWaiting
                      ? Icons.warning_amber
                      : Icons.help_outline,
              color: isOn
                  ? Colors.green
                  : isWaiting
                      ? Colors.amber.shade800
                      : Colors.grey,
              size: 18,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                isOn
                    ? t('scr_homeSharingOn')
                    : isWaiting
                        ? t('scr_locServiceNotRunning')
                        : t('scr_locChecking'),
                style: const TextStyle(fontSize: 13),
                maxLines: 2,
              ),
            ),
            if (isWaiting)
              // Small tap target on purpose: a full IconButton
              // forces a 48px minimum and would double this
              // one-line card's height back to ~60px.
              Tooltip(
                message: t('scr_lockCheckAgain'),
                child: GestureDetector(
                  onTap: () {
                    unawaited(_checkSharingState());
                    unawaited(_ensureBackgroundSharing());
                  },
                  child: const Padding(
                    padding: EdgeInsets.all(5),
                    child: Icon(Icons.refresh, size: 18),
                  ),
                ),
              ),
          ],
        ),
      );
    }
    return Column(
      children: [
        if (!_mapFullscreen) statusWidget,
        if (!_mapFullscreen) _joinRequestsCard(),
        // v0.6.37: the office-hours banner — the hours and
        // whether sharing is ON or OFF right now, always visible.
        if (!_mapFullscreen) const OfficeHoursBanner(),
        if (!_mapFullscreen && _iAmOffline)
          Container(
            width: double.infinity,
            color: Colors.orange.shade100,
            padding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 8,
            ),
            child: Text(
              _smsFallbackOn
                  ? t('scr_homeOfflineSmsOn')
                  : t('scr_homeOfflineSmsOff'),
              style: const TextStyle(fontSize: 13),
            ),
          ),
        Expanded(
          child: Stack(
            children: [
              FlutterMap(
                mapController: _mapController,
                options: MapOptions(
                  initialCenter: osmInitialCenter(viewer: _viewerPosition),
                  initialZoom: osmMapInitialZoom,
                  onMapReady: () => _mapReady = true,
                  // v0.6.19: tap the map to make it fullscreen.
                  onTap: (_, __) {
                    if (!_mapFullscreen) {
                      setState(() => _mapFullscreen = true);
                    }
                  },
                ),
                children: [
                  TileLayer(
                    urlTemplate: osmTileUrlTemplate,
                    userAgentPackageName: osmUserAgentPackageName,
                  ),
                  MarkerLayer(markers: _markers(visibleMembers)),
                ],
              ),
              // Required OSM attribution — always visible,
              // bottom-left (OSM licence).
              Positioned(
                left: 6,
                bottom: 4,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 1,
                  ),
                  color: Colors.white70,
                  child: const Text(
                    '© $osmAttributionText',
                    style: TextStyle(fontSize: 10),
                  ),
                ),
              ),
              // Follow-me: centre the map on my live position.
              Positioned(
                right: 12,
                bottom: 12,
                child: FloatingActionButton.small(
                  heroTag: 'follow_me',
                  onPressed: () => unawaited(_centreOnViewer()),
                  tooltip: t('scr_homeCentreOnMe'),
                  child: const Icon(Icons.my_location),
                ),
              ),
              // v0.6.19: close button, only in fullscreen.
              if (_mapFullscreen)
                Positioned(
                  top: 12,
                  right: 12,
                  child: FloatingActionButton.small(
                    heroTag: 'close_fullscreen',
                    onPressed: () => setState(() => _mapFullscreen = false),
                    tooltip: t('scr_homeCloseFullscreen'),
                    child: const Icon(Icons.close),
                  ),
                ),
            ],
          ),
        ),
        // v0.6.19: the members list is collapsed by default
        // (just a header row) so the map gets most of the
        // screen; tap the header to expand it.
        if (!_mapFullscreen) ...[
          // Members header — just the expandable list title now
          // (the group-call button moved to the AppBar: the
          // header sits at the bottom, under the SOS FABs).
          ListTile(
            dense: true,
            title: Text(tf('scr_homeFamilyCount',
                {'count': visibleMembers.length})),
            trailing: Icon(
              _membersExpanded ? Icons.expand_less : Icons.expand_more,
            ),
            onTap: () => setState(
              () => _membersExpanded = !_membersExpanded,
            ),
          ),
          SizedBox(
            height: _membersExpanded ? 220 : 0,
            child: ListView(
              // Bottom padding clears the floating SOS button —
              // see membersListBottomPadding above. With the
              // second (SMS SOS) button showing, the list needs
              // room for both.
              padding: EdgeInsets.only(
                bottom: smsSosOn
                    ? membersListBottomPadding + 60
                    : membersListBottomPadding,
              ),
              children: [
                // v0.6.37: only monitored members — a worker who
                // is not monitored right now has no card here.
                for (final m in visibleMembers) _memberCard(m),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _memberCard(Member m) {
    final lang = context.watch<LanguageService>();
    final isUrdu = lang.isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    // v0.6.14: measured from THIS phone's live position — never
    // from the old hardcoded Lahore point. '—' while the viewer's
    // position is still unknown.
    final distance = formatMemberDistance(
      viewer: _viewerPosition,
      member: m,
    );
    // Honest offline state (v0.3): last location + when it was
    // last seen + how it arrived (live / SMS / nothing since off).
    final String status;
    if (m.locationViaSms) {
      status = tf('scr_homeSmsStatus', {
        'time': _fmtTime(m.lastSeen),
        'distance': distance,
      });
    } else if (m.isOnline) {
      // Unknown battery (-1) shows no battery part at all — never
      // "-1%" (v0.6.2). A real level keeps showing "Battery 81%".
      // A level older than 30 minutes is marked "(old)" so a stale
      // value is never mistaken for a live one (v0.6.6).
      final batteryPart = m.hasKnownBattery
          ? (m.batteryIsStale
              ? tf('scr_homeBatteryOld', {
                  'battery':
                      tf('scr_homeBatteryPct', {'pct': m.battery}),
                })
              : tf('scr_homeBatteryPct', {'pct': m.battery}))
          : '';
      status = batteryPart.isEmpty
          ? tf('scr_homeMemberOnline', {'distance': distance})
          : tf('scr_homeMemberOnlineBattery', {
              'distance': distance,
              'battery': batteryPart,
            });
    } else {
      status = tf('scr_homeMemberOffline', {
        'time': _fmtTime(m.lastSeen),
        'distance': distance,
      });
    }
    // v0.6.13 (C): uninstall-protection level, when known — the
    // parent sees at a glance which child can uninstall and which
    // cannot. Unknown shows nothing (never a guess).
    final protectionLabel = m.protection.localizedLabel(isUrdu: isUrdu);
    final fullStatus =
        protectionLabel.isEmpty ? status : '$status · $protectionLabel';
    // v0.6.13 (D): "child gayab" notice — a CHILD with no update
    // for 2+ hours. No loud notification (no-data is common);
    // a clear line on the row, keeping "Offline since [time]".
    final now = DateTime.now();
    final showMissing = shouldShowMissingWarning(
      role: m.role,
      isOnline: m.isOnline,
      lastSeen: m.lastSeen,
      now: now,
    );
    // v0.6.16: parent-only remove option — a "⋮" menu on the row.
    // Never on my own row, never for a child. The menu does NOT
    // replace the tap-to-centre (tapping the row still centres
    // the map); only the "⋮" opens the menu.
    final family = context.read<FamilyService>();
    final canRemove = canRemoveMember(
      isAdmin: family.amParent,
      myUid: family.myId,
      targetMemberId: m.id,
    );
    return ListTile(
      // v0.6.15: tap a member's row to centre the map on them.
      onTap:
          m.hasLocation ? () => _moveCamera(LatLng(m.lat!, m.lon!), 14) : null,
      // v0.6.21: tap a member's PICTURE to call them — audio or
      // video. (Tapping the row itself still centres the map.)
      // Never on my own row: I cannot call myself.
      leading: GestureDetector(
        onTap: m.id == family.myId ? null : () => _showCallMenu(m),
        child: CircleAvatar(
          // v0.6.40: sunset colour, stable per member id.
          backgroundColor: avatarColorFor(m.id),
          child: Text(avatarLetter(m.name)),
        ),
      ),
      title: Text(m.name),
      subtitle: showMissing
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(fullStatus),
                Text(
                  missingWarningText(m.lastSeen!, now, isUrdu: isUrdu),
                  style: const TextStyle(color: Colors.orange),
                ),
              ],
            )
          : Text(fullStatus),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          m.locationSharingOn
              ? const Icon(Icons.location_on, color: Colors.green)
              : const Icon(Icons.location_off, color: Colors.red),
          if (canRemove)
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert),
              tooltip: t('scr_homeMemberOptions'),
              onSelected: (value) {
                if (value == 'remove') {
                  unawaited(_confirmRemoveMember(m));
                }
              },
              itemBuilder: (ctx) => [
                PopupMenuItem<String>(
                  value: 'remove',
                  child: Text(
                    t('scr_homeRemoveFromCircle'),
                    style: const TextStyle(color: Colors.red),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// Open the call screen once (v0.6.21). The guard stops the
  /// incoming stream and the notification tap from pushing it
  /// twice for the same call.
  void _openCallScreen() {
    if (_callScreenOpen || !mounted) return;
    _callScreenOpen = true;
    Navigator.of(context)
        .push(
      MaterialPageRoute(builder: (_) => const CallScreen()),
    )
        .then((_) {
      _callScreenOpen = false;
    });
  }

  /// A ringing call arrived for me — open it if one is waiting.
  void _openIncomingCall() {
    final calls = context.read<CallService>();
    if (calls.incomingCall == null) return;
    _openCallScreen();
  }

  /// Tap a member's picture (v0.6.21): pick audio or video call.
  /// A failed start (offline, no permission, demo mode) shows the
  /// plain-words error; a started call opens the call screen.
  Future<void> _showCallMenu(Member m) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final type = await showModalBottomSheet<CallType>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.call),
              title: Text(tf('scr_homeAudioCall', {'name': m.name})),
              onTap: () => Navigator.pop(ctx, CallType.audio),
            ),
            ListTile(
              leading: const Icon(Icons.videocam),
              title: Text(tf('scr_homeVideoCall', {'name': m.name})),
              onTap: () => Navigator.pop(ctx, CallType.video),
            ),
          ],
        ),
      ),
    );
    if (type == null || !mounted) return;
    final calls = context.read<CallService>();
    final error = await calls.startCall(callees: [m], type: type);
    if (!mounted) return;
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error)),
      );
      return;
    }
    _openCallScreen();
  }

  /// Call sheet (v0.6.29): tap a name to call that person
  /// directly (audio/video choice, same as tapping their picture),
  /// or tap "Group call" to tick several members and call them all
  /// at once (conference). The v0.6.21 dialog is kept for the
  /// conference part only — the sheet is the entry point.
  Future<void> _showCallSheet(List<Member> members) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final family = context.read<FamilyService>();
    final others = members.where((m) => m.id != family.myId).toList();
    if (others.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(t('scr_homeNoOneToCall')),
        ),
      );
      return;
    }
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.group_add),
              title: Text(t('scr_homeGroupCall')),
              subtitle: Text(t('scr_homeGroupCallHint')),
              onTap: () => Navigator.pop(ctx, 'group'),
            ),
            const Divider(height: 1),
            for (final m in others)
              ListTile(
                leading: CircleAvatar(
                  // v0.6.40: sunset colour, stable per member id.
                  backgroundColor: avatarColorFor(m.id),
                  child: Text(avatarLetter(m.name)),
                ),
                title: Text(m.name),
                // v0.6.34 fault #8: two separate working buttons on
                // the row itself — audio (phone icon) and video
                // (camera icon). One tap selects that member and
                // starts that call type, no second sheet.
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.call),
                      tooltip: t('scr_homeAudioCallBtn'),
                      onPressed: () => Navigator.pop(ctx, 'audio:${m.id}'),
                    ),
                    IconButton(
                      icon: const Icon(Icons.videocam),
                      tooltip: t('scr_homeVideoCallBtn'),
                      onPressed: () => Navigator.pop(ctx, 'video:${m.id}'),
                    ),
                  ],
                ),
                onTap: () => Navigator.pop(ctx, m.id),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'group') {
      await _showGroupCallPicker(members);
      return;
    }
    // v0.6.34 fault #8: a row button was tapped — call that member
    // directly with the chosen type (no second sheet). Same
    // error-Snackbar + open-call-screen pattern as _showCallMenu.
    for (final type in CallType.values) {
      final prefix = '${type.name}:';
      if (choice.startsWith(prefix)) {
        final target = others
            .where((m) => m.id == choice.substring(prefix.length))
            .toList();
        if (target.isEmpty) return;
        final calls = context.read<CallService>();
        final error = await calls.startCall(callees: target, type: type);
        if (!mounted) return;
        if (error != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(error)),
          );
          return;
        }
        _openCallScreen();
        return;
      }
    }
    final target = others.where((m) => m.id == choice).toList();
    if (target.isEmpty) return;
    await _showCallMenu(target.first);
  }

  /// Group call (v0.6.21): tick the members to invite, then pick
  /// audio or video — a conference call to all of them at once.
  Future<void> _showGroupCallPicker(List<Member> members) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final family = context.read<FamilyService>();
    final others = members.where((m) => m.id != family.myId).toList();
    if (others.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(t('scr_homeNoOneToCall')),
        ),
      );
      return;
    }
    final selected = <String>{};
    // v0.6.34 fault #8: the audio/video buttons are disabled for a
    // real reason only (nothing selected, or already in a call) —
    // and the reason is shown inline, never a silent dead button.
    final inCall =
        context.read<CallService>().state != CallUiState.idle;
    final type = await showDialog<CallType>(
      context: context,
        builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(t('scr_homeGroupCallPick')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final m in others)
                CheckboxListTile(
                  title: Text(m.name),
                  value: selected.contains(m.id),
                  onChanged: (v) {
                    setDialogState(() {
                      if (v == true) {
                        selected.add(m.id);
                      } else {
                        selected.remove(m.id);
                      }
                    });
                  },
                ),
              if (selected.isEmpty)
                Text(
                  t('scr_homePickMemberFirst'),
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              if (selected.isNotEmpty && inCall)
                Text(
                  t('scr_homeAlreadyInCall'),
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('cancel')),
            ),
            FilledButton.icon(
              onPressed: callButtonsEnabled(
                      hasSelection: selected.isNotEmpty, inCall: inCall)
                  ? () => Navigator.pop(ctx, CallType.audio)
                  : null,
              icon: const Icon(Icons.call),
              label: Text(t('scr_homeAudioCallBtn')),
            ),
            FilledButton.icon(
              onPressed: callButtonsEnabled(
                      hasSelection: selected.isNotEmpty, inCall: inCall)
                  ? () => Navigator.pop(ctx, CallType.video)
                  : null,
              icon: const Icon(Icons.videocam),
              label: Text(t('scr_homeVideoCallBtn')),
            ),
          ],
        ),
      ),
    );
    if (type == null || !mounted) return;
    final callees = others.where((m) => selected.contains(m.id)).toList();
    final calls = context.read<CallService>();
    final error = await calls.startCall(callees: callees, type: type);
    if (!mounted) return;
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error)),
      );
      return;
    }
    _openCallScreen();
  }

  /// The alerts centre (v0.6.21): bottom sheet with every member
  /// separately, their own count, and what each alert was, with
  /// its time. Closing it marks everything read (the bell badge
  /// clears; the counts stay).
  Future<void> _showAlertsCenter() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => const AlertsCenterSheet(),
    );
    if (!mounted) return;
    await context.read<AlertHistoryService>().markAllRead();
  }

  /// Remove a member (v0.6.16, parent only): confirm dialog first,
  /// then the parent PIN, then the removal. Wrong PIN blocks and
  /// nothing is deleted — askParentPin only calls onUnlocked on a
  /// correct PIN. The service re-checks parent + not-self, so a
  /// child calling the service directly still fails.
  Future<void> _confirmRemoveMember(Member m) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tf('scr_homeRemoveTitle', {'name': m.name})),
        content: Text(tf('scr_homeRemoveBody', {'name': m.name})),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('scr_homeRemove')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await askParentPin(
      context,
      onUnlocked: () {
        unawaited(_doRemoveMember(m));
      },
    );
  }

  Future<void> _doRemoveMember(Member m) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final family = context.read<FamilyService>();
    final (ok, error) = await family.removeMember(m.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? tf('scr_homeRemoved', {'name': m.name})
              : (error ?? tf('scr_homeRemoveFailed', {'name': m.name})),
        ),
      ),
    );
  }

  Future<void> _sendSos(BuildContext context) =>
      _sendAlert(context, viaSms: false);

  /// v0.6.18: the SEPARATE SMS SOS button. It asks FIRST, because
  /// it costs money (~Rs. 2 per member SMS, charged to this SIM):
  /// nothing is sent unless the user confirms. Only for a real
  /// emergency — when the net is off or the family's apps are
  /// closed, so the normal SOS cannot reach them.
  Future<void> _sendSmsSos(BuildContext context) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t('scr_homeSendSmsSosTitle')),
        content: Text(t('scr_homeSendSmsSosBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t('scr_homeSendSms')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await _sendAlert(context, viaSms: true);
  }

  Future<void> _sendAlert(BuildContext context, {required bool viaSms}) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    // v0.6.37: the office circle is closed — no SOS in it until
    // it opens again (the user's words: "Time ke baad koi chat,
    // koi SOS nahi"). Per office circle only; a family circle is
    // never closed. Say so plainly instead of sending nothing
    // and looking broken.
    final office = context.read<OfficeHoursService>();
    if (office.isOffice && !office.isOpen()) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t('office_closedSos'))),
        );
      }
      return;
    }
    final family = context.read<FamilyService>();
    final sync = context.read<SyncService>();
    final sosSms = context.read<SosSmsService>();
    final mine = family.myMember;
    // v0.3: the SOS event goes to the whole circle (RTDB) so the
    // parent's phone gets it live; FCM push for the same event
    // needs a server (see NotificationService — not faked here).
    var rtdbSent = false;
    if (sync.isAvailable && sync.activeCircleId != null && mine != null) {
      await sync.sendEvent(
        sync.activeCircleId!,
        CircleEvent(
          type: 'sos',
          fromUid: mine.id,
          fromName: mine.name,
          at: DateTime.now(),
          lat: mine.lat,
          lon: mine.lon,
        ),
      );
      rtdbSent = true;
    }
    // v0.6.18: SOS by SMS to the whole family — only from the
    // separate SMS SOS button (viaSms), never from the normal SOS
    // button. It works even when the app is closed on their phones
    // (and even when THIS phone has no data), because it needs no
    // server and no internet, only mobile signal. It runs whether
    // or not the RTDB event above went out. Costs the sender
    // ~Rs. 2 per member SMS without a bundle; a successful batch
    // is throttled for 60 s so a double-tap does not charge twice.
    var smsSent = 0;
    var smsNeeded = false;
    var smsDenied = false;
    var smsThrottled = false;
    if (viaSms && mine != null) {
      final result = await sosSms.sendSosSms(
        fromName: mine.name,
        members: family.members,
        senderId: mine.id,
        lat: mine.lat,
        lon: mine.lon,
      );
      smsSent = result.sent;
      smsNeeded = result.recipients > 0;
      smsDenied = result.permissionDenied;
      smsThrottled = result.throttled;
    }
    if (!context.mounted) return;
    final String message;
    if (rtdbSent && smsSent > 0) {
      message = smsSent == 1
          ? t('scr_homeSosSentSmsOne')
          : tf('scr_homeSosSentSmsMany', {'count': smsSent});
    } else if (rtdbSent && smsDenied && smsNeeded) {
      message = t('scr_homeSosSmsBlocked');
    } else if (rtdbSent && smsNeeded && smsSent == 0 && !smsThrottled) {
      // v0.6.34 QA: SMS was needed and nothing went out, but the
      // old code fell through to plain "SOS sent" — the user
      // believed the SMS reached their family when it did not.
      // Say so plainly so they can retry.
      message = t('scr_homeSosSmsFailed');
    } else if (rtdbSent && viaSms && !smsNeeded && !smsThrottled) {
      // v0.6.34 QA: same lie the other way — nobody has a mobile
      // number saved, so no SMS could be sent at all, yet the old
      // "SOS sent" hid it.
      message = t('scr_homeSosNoNumbers');
    } else if (rtdbSent) {
      message = t('sosSent');
    } else if (smsSent > 0) {
      message = smsSent == 1
          ? t('scr_homeSosSentSmsOnlyOne')
          : tf('scr_homeSosSentSmsOnlyMany', {'count': smsSent});
    } else if (smsThrottled) {
      message = t('scr_homeSosThrottled');
    } else if (smsDenied) {
      message = t('scr_homeSosSmsDenied');
    } else {
      message = t('scr_homeSosFailed');
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }
}

/// The alerts bell (v0.6.21) — AppBar icon with the total unread
/// SOS/alert count as a red badge. Zero unread = a plain bell,
/// no badge. The count comes from AlertHistoryService.
class _AlertsBell extends StatelessWidget {
  const _AlertsBell({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final unread = context.watch<AlertHistoryService>().totalUnread;
    return Stack(
      alignment: Alignment.center,
      children: [
        IconButton(
          icon: const Icon(Icons.notifications),
          tooltip: tr(context.read<LanguageService>().isUrdu, 'alerts'),
          onPressed: onTap,
        ),
        if (unread > 0)
          Positioned(
            right: 6,
            top: 6,
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: const BoxDecoration(
                color: Colors.red,
                shape: BoxShape.circle,
              ),
              constraints: const BoxConstraints(
                minWidth: 18,
                minHeight: 18,
              ),
              child: Text(
                unread > 99 ? '99+' : '$unread',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
