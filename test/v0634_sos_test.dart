import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:apnacircle/core/alert_notification.dart';
import 'package:apnacircle/core/alert_sound.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/notification_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// SOS alert bell (v0.6.34, fault #3).
///
/// User-reported 29 Nov 2026: an SOS/alert arriving while the app
/// was open made NO sound at all — only a red SnackBar and the
/// bell-icon badge. The only sound the app had was the
/// notification-channel siren (v0.6.17), which the system plays
/// when it posts the notification; nothing in the app itself ever
/// played a sound. Fix: `NotificationService.showAlert` — the
/// single choke point for both delivery paths (foreground FCM and
/// the live RTDB event listener) — now also rings an in-app bell
/// through the same `audioplayers` player the chat screen uses for
/// voice notes: the existing siren, looped, at full volume (1.0),
/// for exactly 4 seconds.
///
/// HONEST LIMIT: a real audible bell cannot be verified in
/// `flutter test` — there is no speaker in the test harness. These
/// tests cover the trigger logic, the constants and the play/stop
/// sequencing with a fake player; the actual sound needs a
/// live-device check (see the fix report).
void main() {
  group('bell constants (v0.6.34) — 4 seconds, full volume', () {
    test('duration is exactly 4 seconds', () {
      expect(AlertSound.duration, const Duration(seconds: 4));
    });

    test('volume is full (1.0)', () {
      expect(AlertSound.volume, 1.0);
    });

    test('asset is the registered Flutter asset', () {
      expect(AlertSound.assetPath, 'sounds/sos_alert.wav');
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, contains('assets/sounds/sos_alert.wav'));
    });
  });

  group('bell trigger (v0.6.34) — alerts ring, chat never does', () {
    test('SOS rings', () {
      expect(AlertSound.shouldRingFor('sos'), isTrue);
    });

    test('every other alert type rings', () {
      for (final type in [
        'lowBattery',
        'phoneOff',
        'internetOff',
        'locationOff',
        'simChanged',
        'adminDisabled',
        'alert',
        'unknownFutureType',
      ]) {
        expect(AlertSound.shouldRingFor(type), isTrue, reason: type);
      }
    });

    test('plain chat messages never ring the bell', () {
      expect(AlertSound.shouldRingFor('chat'), isFalse);
    });

    test('empty type never rings', () {
      expect(AlertSound.shouldRingFor(''), isFalse);
    });
  });

  group('bell asset (v0.6.34) — the v0.6.17 siren, as a Flutter asset', () {
    test('asset exists and is byte-identical to the channel siren', () {
      final asset = File('assets/sounds/sos_alert.wav');
      final raw = File('android/app/src/main/res/raw/sos_alert.wav');
      expect(asset.existsSync(), isTrue);
      expect(raw.existsSync(), isTrue);
      expect(asset.readAsBytesSync(), raw.readAsBytesSync());
    });

    test('siren is long enough to loop cleanly over 4 seconds', () {
      final bytes = File('assets/sounds/sos_alert.wav').readAsBytesSync();
      // 3-second siren, looped: the 4-second ring is 1 full play
      // plus 1 second of the loop — never silence mid-ring.
      expect(_wavDurationMs(bytes), greaterThanOrEqualTo(2500));
    });
  });

  group('AlertSoundPlayer sequencing (v0.6.34) — fake player', () {
    test('ring plays once at full volume and stops after 4 seconds',
        () async {
      final fake = _FakeBell();
      final player = AlertSoundPlayer(
        playBell: fake.play,
        stopBell: fake.stop,
        createTimer: fake.createTimer,
      );

      await player.ring();
      expect(fake.playVolumes, [1.0]);
      expect(player.isRinging, isTrue);
      expect(fake.timerDurations, [const Duration(seconds: 4)]);

      // The 4-second timer fires: the bell stops.
      fake.fireTimers();
      await Future<void>.delayed(Duration.zero);
      expect(fake.stopCalls, 1);
      expect(player.isRinging, isFalse);
      await player.dispose();
    });

    test('v0.6.41: a second alert inside the window is DROPPED — '
        'the bell still stops at the ORIGINAL 4-second mark', () async {
      // The v0.6.34 version of this test asserted the old rule
      // (re-ring restarts the 4 seconds). That rule was the bug:
      // re-triggers faster than every 4 s kept the bell ringing
      // forever (user-reported 5 Dec 2026). New rule: one ring =
      // max 4 s; a re-trigger while ringing is ignored entirely.
      final fake = _FakeBell();
      final player = AlertSoundPlayer(
        playBell: fake.play,
        stopBell: fake.stop,
        createTimer: fake.createTimer,
      );

      await player.ring();
      await player.ring();
      expect(fake.playVolumes, [1.0]);
      // Only ONE stop timer exists — the second ring created none.
      expect(fake.timerDurations, [const Duration(seconds: 4)]);
      expect(player.isRinging, isTrue);

      // The ORIGINAL 4-second timer fires: the bell stops, once.
      fake.fireTimers();
      await Future<void>.delayed(Duration.zero);
      expect(fake.stopCalls, 1);
      expect(player.isRinging, isFalse);
      expect(fake.timerCallbacks, isEmpty);
      await player.dispose();
    });

    test('stop silences the bell immediately', () async {
      final fake = _FakeBell();
      final player = AlertSoundPlayer(
        playBell: fake.play,
        stopBell: fake.stop,
        createTimer: fake.createTimer,
      );

      await player.ring();
      await player.stop();
      expect(fake.stopCalls, 1);
      expect(player.isRinging, isFalse);
      await player.dispose();
    });
  });

  group('NotificationService.showAlert rings the bell (v0.6.34)', () {
    test('SOS alert rings once; the FCM+RTDB duplicate does not '
        're-ring (60 s dedupe)', () async {
      final fake = _FakeBell();
      final service = NotificationService(
        SyncService(AuthService()),
        alertSound: AlertSoundPlayer(
          playBell: fake.play,
          stopBell: fake.stop,
          createTimer: fake.createTimer,
        ),
      );

      const alert = AlertNotification(
        title: 'SOS',
        body: 'Mehvish sent an SOS',
        type: 'sos',
        isSos: true,
        dedupeKey: 'event:sos:uid-1:12345',
      );
      // Local notifications are not ready in a unit test (no
      // platform channel), so showAlert returns false — but the
      // bell must still have rung: the bell is the in-app sound,
      // it must not depend on the plugin initialising.
      expect(await service.showAlert(alert), isFalse);
      expect(fake.playVolumes, [1.0]);

      // Same alert again inside the dedupe window: no second ring.
      expect(await service.showAlert(alert), isFalse);
      expect(fake.playVolumes, [1.0]);
      service.dispose();
    });

    test('a chat-type alert never rings the bell', () async {
      final fake = _FakeBell();
      final service = NotificationService(
        SyncService(AuthService()),
        alertSound: AlertSoundPlayer(
          playBell: fake.play,
          stopBell: fake.stop,
          createTimer: fake.createTimer,
        ),
      );

      await service.showAlert(
        const AlertNotification(
          title: 'chat',
          body: 'hello',
          type: 'chat',
          isSos: false,
          dedupeKey: 'event:chat:uid-1:12345',
        ),
      );
      expect(fake.playVolumes, isEmpty);
      service.dispose();
    });
  });
}

/// Fake bell: records play volumes / stop calls, and captures the
/// stop-timer callbacks so the test can fire them on demand
/// instead of waiting a real 4 seconds. The returned [Timer] is a
/// real, far-future timer that the player cancels on stop/dispose.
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

/// Duration of a PCM WAV file in milliseconds, parsed from its
/// 44-byte header (no audio libraries needed).
int _wavDurationMs(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final sampleRate = data.getUint32(24, Endian.little);
  final channels = data.getUint16(22, Endian.little);
  final bitsPerSample = data.getUint16(34, Endian.little);
  final dataSize = data.getUint32(40, Endian.little);
  final bytesPerSecond = sampleRate * channels * (bitsPerSample ~/ 8);
  return (dataSize * 1000) ~/ bytesPerSecond;
}
