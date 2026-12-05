import 'dart:async';

import 'package:apnacircle/core/alert_sound.dart';
import 'package:apnacircle/core/call_ringtone.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/screens/home_map_screen.dart';
import 'package:apnacircle/services/alert_history_service.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/billing_service.dart';
import 'package:apnacircle/services/call_service.dart';
import 'package:apnacircle/services/chat_delete_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/join_request_service.dart';
import 'package:apnacircle/services/media_service.dart';
import 'package:apnacircle/services/notification_service.dart';
import 'package:apnacircle/services/onboarding_service.dart';
import 'package:apnacircle/services/pin_service.dart';
import 'package:apnacircle/services/sms_location_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/services/trial_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'office_hours_test_helper.dart';

/// SOS bell never-stops bug (v0.6.41, user-reported 5 Dec 2026).
///
/// Live test: parent pressed SOS once, the child's phone bell
/// started ringing and NEVER stopped. User's requirement: the
/// bell rings only 4 seconds, for everyone.
///
/// Root causes (all three fed each other):
/// 1. `AlertSoundPlayer.ring()` CANCELLED the pending 4-second
///    stop and started a FRESH 4-second window on every
///    re-trigger — re-triggers faster than every 4 s kept the
///    bell ringing forever.
/// 2. `SyncService.subscribeEvents` uses RTDB `onChildAdded`,
///    which replays ALL stored events on every (re)subscribe /
///    reconnect — and events are never deleted. `CircleEvent`
///    carried no id (the push key was dropped), so the receiver
///    had no way to recognise a replay.
/// 3. The only dedupe was the 60-second minute-bucket key built
///    from RECEIPT time — a replay in a new minute bucket got a
///    new key and rang again.
///
/// Fix (v0.6.41): (a) `CircleEvent.id` = the RTDB push key,
/// passed by `subscribeEvents`; (b) `showAlertFromEvent` drops
/// stale events (> 10 min old) and events whose id was already
/// shown (bounded seen-set, 500); (c) `ring()` HARD CAP — a
/// re-trigger while ringing is dropped entirely, so one ring is
/// max 4 seconds.
///
/// HONEST LIMIT: a real audible bell cannot be verified in
/// `flutter test` — no speaker in the harness. These tests cover
/// the trigger/dedupe logic and the play/stop sequencing with a
/// fake player (same pattern as v0634_sos_test.dart); the actual
/// sound needs a live-device check.
void main() {
  group('v0.6.41 — ring() hard cap: one ring is max 4 seconds', () {
    test('ring() twice in a row: stop fires at the ORIGINAL 4s '
        'mark, exactly once, no second stop pending', () async {
      final fake = _FakeBell();
      final player = AlertSoundPlayer(
        playBell: fake.play,
        stopBell: fake.stop,
        createTimer: fake.createTimer,
      );

      await player.ring();
      await player.ring();
      // The second ring was dropped: one playback, ONE timer.
      expect(fake.playVolumes, [1.0]);
      expect(fake.timerDurations, [const Duration(seconds: 4)]);
      expect(player.isRinging, isTrue);

      // Advance the (fake) timer 4 s: the bell stops, once.
      fake.fireTimers();
      await Future<void>.delayed(Duration.zero);
      expect(fake.stopCalls, 1);
      expect(player.isRinging, isFalse);
      // No second stop pending anywhere.
      expect(fake.timerCallbacks, isEmpty);
      await player.dispose();
    });

    test('after the bell stopped, a new ring starts fresh', () async {
      final fake = _FakeBell();
      final player = AlertSoundPlayer(
        playBell: fake.play,
        stopBell: fake.stop,
        createTimer: fake.createTimer,
      );

      await player.ring();
      fake.fireTimers();
      await Future<void>.delayed(Duration.zero);
      expect(fake.stopCalls, 1);

      await player.ring();
      expect(fake.playVolumes, [1.0, 1.0]);
      expect(fake.timerDurations, [
        const Duration(seconds: 4),
        const Duration(seconds: 4),
      ]);
      await player.dispose();
    });
  });

  group('v0.6.41 — showAlertFromEvent replay guards', () {
    NotificationService serviceWithBell(_FakeBell fake) =>
        NotificationService(
          SyncService(AuthService()),
          alertSound: AlertSoundPlayer(
            playBell: fake.play,
            stopBell: fake.stop,
            createTimer: fake.createTimer,
          ),
        );

    CircleEvent event({
      required String id,
      String type = 'sos',
      String fromUid = 'uid-1',
      DateTime? at,
    }) =>
        CircleEvent(
          id: id,
          type: type,
          fromUid: fromUid,
          fromName: 'Mehvish',
          at: at ?? DateTime.now(),
        );

    test('same event id delivered twice: second returns false, '
        'bell rings once', () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);

      expect(await service.showAlertFromEvent(event(id: 'push-key-1')),
          isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(fake.playVolumes, [1.0]);

      // Reconnect replay of the SAME event: dropped, no re-ring.
      expect(await service.showAlertFromEvent(event(id: 'push-key-1')),
          isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(fake.playVolumes, [1.0]);
      service.dispose();
    });

    test('stale event (11 minutes old, fresh id): returns false, '
        'no ring', () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);

      expect(
        await service.showAlertFromEvent(event(
          id: 'push-key-stale',
          at: DateTime.now().subtract(const Duration(minutes: 11)),
        )),
        isFalse,
      );
      await Future<void>.delayed(Duration.zero);
      expect(fake.playVolumes, isEmpty);
      service.dispose();
    });

    test('fresh event with a new id: rings', () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);

      // Local notifications are not ready in a unit test (no
      // platform channel), so showAlertFromEvent returns false —
      // but the bell must still have rung, as in v0634.
      expect(await service.showAlertFromEvent(event(id: 'push-key-2')),
          isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(fake.playVolumes, [1.0]);
      service.dispose();
    });

    test('two DIFFERENT fresh event ids in the same minute: '
        'both ring (dedupe must not collapse distinct events)',
        () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);

      expect(await service.showAlertFromEvent(
        event(id: 'push-key-a', fromUid: 'uid-1'),
      ), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(fake.playVolumes, [1.0]);

      // First 4-second ring ends, then the second distinct event
      // arrives in the same minute: it must ring too — the seen
      // set only ever blocks the SAME id.
      fake.fireTimers();
      await Future<void>.delayed(Duration.zero);
      expect(
        await service.showAlertFromEvent(
          event(id: 'push-key-b', fromUid: 'uid-2'),
        ),
        isFalse,
      );
      await Future<void>.delayed(Duration.zero);
      expect(fake.playVolumes, [1.0, 1.0]);
      service.dispose();
    });
  });

  group('v0.6.41 — stopAlertBell() + isAlertBellRinging', () {
    NotificationService serviceWithBell(_FakeBell fake) =>
        NotificationService(
          SyncService(AuthService()),
          alertSound: AlertSoundPlayer(
            playBell: fake.play,
            stopBell: fake.stop,
            createTimer: fake.createTimer,
          ),
        );

    test('stopAlertBell() while ringing stops the player', () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);

      await service.showAlertFromEvent(CircleEvent(
        id: 'stop-1',
        type: 'sos',
        fromUid: 'uid-1',
        fromName: 'Mehvish',
        at: DateTime.now(),
      ));
      await Future<void>.delayed(Duration.zero);
      expect(service.isAlertBellRinging, isTrue);

      await service.stopAlertBell();
      expect(fake.stopCalls, 1);
      expect(service.isAlertBellRinging, isFalse);
      service.dispose();
    });

    test('stopAlertBell() when not ringing is a no-op, never throws',
        () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);

      expect(service.isAlertBellRinging, isFalse);
      await service.stopAlertBell();
      expect(fake.stopCalls, 0);
      expect(service.isAlertBellRinging, isFalse);
      service.dispose();
    });

    test('isAlertBellRinging: false -> true on ring -> false on the '
        '4s auto-stop, and listeners are notified', () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);
      var notified = 0;
      service.addListener(() => notified++);

      expect(service.isAlertBellRinging, isFalse);
      await service.showAlertFromEvent(CircleEvent(
        id: 'stop-2',
        type: 'sos',
        fromUid: 'uid-1',
        fromName: 'Mehvish',
        at: DateTime.now(),
      ));
      await Future<void>.delayed(Duration.zero);
      expect(service.isAlertBellRinging, isTrue);
      expect(notified, greaterThanOrEqualTo(1));

      // The automatic 4-second stop: ringing flips back to false
      // and listeners hear about it (the stop button hides).
      final notifiedBeforeStop = notified;
      fake.fireTimers();
      await Future<void>.delayed(Duration.zero);
      expect(fake.stopCalls, 1);
      expect(service.isAlertBellRinging, isFalse);
      expect(notified, greaterThan(notifiedBeforeStop));
      service.dispose();
    });

    test('isAlertBellRinging: false after a manual stop, and '
        'listeners are notified', () async {
      final fake = _FakeBell();
      final service = serviceWithBell(fake);
      var notified = 0;
      service.addListener(() => notified++);

      await service.showAlertFromEvent(CircleEvent(
        id: 'stop-3',
        type: 'sos',
        fromUid: 'uid-1',
        fromName: 'Mehvish',
        at: DateTime.now(),
      ));
      await Future<void>.delayed(Duration.zero);
      expect(service.isAlertBellRinging, isTrue);
      final notifiedWhileRinging = notified;

      await service.stopAlertBell();
      expect(service.isAlertBellRinging, isFalse);
      expect(notified, greaterThan(notifiedWhileRinging));
      service.dispose();
    });
  });

  group('v0.6.41 — SOS SnackBar stop action (widget test)', () {
    testWidgets('SOS SnackBar shows "Stop bell" for 4 s; tapping '
        'it stops the bell', (tester) async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});

      // runAsync windows below let Home's real background work
      // run (map tiles, location publish, foreground-task check)
      // — mock the plugin channels it touches so that work fails
      // silent instead of surfacing unhandled async errors.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => '/tmp',
      );
      // CallService builds a real CallRingtonePlayer (real
      // AudioPlayer) at construction — inject fakes so no real
      // player is ever created in this test (its 'create' call
      // returns a random UUID player id, so the per-player event
      // channel cannot be mocked by name).
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('xyz.luan/audioplayers.global'),
        (call) async => null,
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('flutter_foreground_task/methods'),
        (call) async {
          if (call.method == 'isRunningService') return false;
          return null;
        },
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/geolocator'),
        (call) async {
          if (call.method == 'checkPermission') return 0; // denied
          if (call.method == 'requestPermission') return 0; // denied
          return null;
        },
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/connectivity'),
        (call) async {
          // connectivity_plus 6.x calls the method 'check', NOT
          // 'checkConnectivity' (see MethodChannelConnectivity in
          // connectivity_plus_platform_interface 2.1.0). Answering
          // the wrong name returns [] -> the app thinks it is
          // offline -> the SMS-permission dialog opens and
          // _afterFirstFrame never registers the event listener.
          if (call.method == 'check') return <String>['wifi'];
          if (call.method == 'checkConnectivity') {
            return <String>['wifi'];
          }
          return null;
        },
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(
        'dev.fluttercommunity.plus/connectivity_status',
        (message) async {
          const codec = StandardMethodCodec();
          final call = codec.decodeMethodCall(message);
          if (call.method == 'listen' || call.method == 'cancel') {
            return codec.encodeSuccessEnvelope(null);
          }
          return null;
        },
      );

      final auth = AuthService();
      final sync = SyncService(auth);
      final family = FamilyService()..attachSync(sync);
      final fake = _FakeBell();
      final notifications = NotificationService(
        sync,
        alertSound: AlertSoundPlayer(
          playBell: fake.play,
          stopBell: fake.stop,
          createTimer: fake.createTimer,
        ),
      );
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => LanguageService()),
            ChangeNotifierProvider.value(value: auth),
            ChangeNotifierProvider.value(value: sync),
            ChangeNotifierProvider.value(value: PinService()),
            ChangeNotifierProvider.value(value: OnboardingService()),
            ChangeNotifierProvider.value(
                value: JoinRequestService(sync: sync, auth: auth)),
            ChangeNotifierProvider(create: (_) => TrialService()),
            ChangeNotifierProvider(create: (_) => BillingService()),
            ChangeNotifierProvider.value(value: notifications),
            ChangeNotifierProvider.value(value: family),
            ChangeNotifierProvider.value(
              value: testOfficeHours(sync: sync, family: family),
            ),
            ChangeNotifierProvider.value(
              value: CallService(
                family: family,
                // Fake ringtone player: the default builds a real
                // AudioPlayer, whose platform channels have no
                // implementation in tests.
                ringtonePlayer: CallRingtonePlayer(
                  playRing: ({required double volume}) async {},
                  stopRing: () async {},
                  vibrate: () async {},
                  createTimer: (duration, callback) =>
                      Timer(const Duration(days: 365), () {}),
                ),
              ),
            ),
            ChangeNotifierProvider.value(
              value: AlertHistoryService(family: family),
            ),
            ChangeNotifierProvider.value(
              value: ChatDeleteService(family: family),
            ),
            Provider.value(value: MediaService(sync)),
            Provider.value(value: SmsLocationService()),
          ],
          child: const MaterialApp(home: HomeMapScreen()),
        ),
      );
      // No pumpAndSettle: the screen runs a 60 s periodic
      // location timer, which would make pumpAndSettle time out.
      await tester.pump();
      await tester.pump();
      await tester.pump();
      // _afterFirstFrame awaits several method-channel calls
      // (SharedPreferences, SMS, connectivity) — real async work
      // that the FakeAsync test zone stalls. Each runAsync window
      // lets the currently-pending call finish; pumps between
      // them advance the chain to the next await, until the
      // circle-event listener is registered. Without this the
      // broadcast event below is emitted before anyone listens
      // and is lost.
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(() async {
          await Future<void>.delayed(
            const Duration(milliseconds: 300),
          );
        });
        await tester.pump();
      }

      // An SOS arrives from another member (test hook — the
      // production path is RTDB, which has no Firebase here).
      family.emitTestEvent(CircleEvent(
        id: 'widget-sos-1',
        type: 'sos',
        fromUid: 'uid-1',
        fromName: 'Mehvish',
        at: DateTime.now(),
      ));
      await tester.pump();
      await tester.pump();
      // The SnackBar slides in over 250 ms — at animation t=0
      // its box is 0 px high, so a tap at the action's centre
      // misses the button entirely. Advance past the entrance
      // (still inside the 4-second SnackBar lifetime).
      await tester.pump(const Duration(milliseconds: 300));

      // The red SnackBar is up, the bell is ringing, and the stop
      // action is on it — living exactly as long as the bell.
      expect(find.text('SOS from Mehvish!'), findsOneWidget);
      expect(find.text('Stop bell'), findsOneWidget);
      final snackBar = tester.widget<SnackBar>(find.byType(SnackBar));
      expect(snackBar.duration, const Duration(seconds: 4));
      expect(notifications.isAlertBellRinging, isTrue);

      // One tap on the stop action silences the bell at once —
      // no waiting out the 4 seconds.
      await tester.tap(find.text('Stop bell'));
      await tester.pump();
      expect(fake.stopCalls, 1);
      expect(notifications.isAlertBellRinging, isFalse);

      notifications.dispose();
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    });
  });
}

/// Fake bell: records play volumes / stop calls, and captures the
/// stop-timer callbacks so the test can fire them on demand
/// instead of waiting a real 4 seconds. Same pattern as
/// v0634_sos_test.dart. The returned [Timer] is a real, far-future
/// timer that the player cancels on stop/dispose.
class _FakeBell {
  final List<double> playVolumes = [];
  int stopCalls = 0;
  final List<Duration> timerDurations = [];
  final List<void Function()> timerCallbacks = [];

  Future<void> play({required double volume}) async {
    playVolumes.add(volume);
  }

  Future<void> stop() async {
    stopCalls++;
  }

  Timer createTimer(Duration duration, void Function() callback) {
    timerDurations.add(duration);
    timerCallbacks.add(callback);
    return Timer(const Duration(days: 365), () {});
  }

  void fireTimers() {
    for (final callback in timerCallbacks) {
      callback();
    }
    timerCallbacks.clear();
  }
}
