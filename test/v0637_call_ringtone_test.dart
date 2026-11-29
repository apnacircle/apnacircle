import 'dart:async';

import 'package:apnacircle/core/call_ringtone.dart';
import 'package:flutter_test/flutter_test.dart';

/// v0.6.37 — the incoming-call ringtone (fault #3).
///
/// Before this version there was NO in-app ringtone at all: the
/// only sound was a one-shot 3-second notification siren, so an
/// incoming call arrived in silence. The player below is tested
/// with fakes (no speaker exists in `flutter test`): ring once at
/// full volume, vibrate on every loop, stop on accept / decline /
/// timeout / end, and never ring twice at once. The actual
/// audible ring needs a live-device check.
void main() {
  group('CallRingtone constants', () {
    test('a distinct ringtone asset, NOT the SOS siren', () {
      expect(CallRingtone.assetPath, 'sounds/call_ringtone.wav');
      expect(CallRingtone.assetPath, isNot('sounds/sos_alert.wav'));
    });

    test('full volume, 3-second loop', () {
      expect(CallRingtone.volume, 1.0);
      expect(CallRingtone.loopDuration, const Duration(seconds: 3));
    });
  });

  group('CallRingtonePlayer sequencing (fakes)', () {
    late List<double> playedVolumes;
    late int stopCalls;
    late int vibrateCalls;
    late List<void Function()> timerCallbacks;
    late CallRingtonePlayer player;

    setUp(() {
      playedVolumes = [];
      stopCalls = 0;
      vibrateCalls = 0;
      timerCallbacks = [];
      player = CallRingtonePlayer(
        playRing: ({required double volume}) async {
          playedVolumes.add(volume);
        },
        stopRing: () async {
          stopCalls++;
        },
        vibrate: () async {
          vibrateCalls++;
        },
        createTimer: (duration, callback) {
          // A fake timer: records the callback (one per loop) and
          // returns a Timer that never fires on its own — the
          // test invokes the callback to simulate a loop.
          timerCallbacks.add(callback);
          return Timer(const Duration(days: 1), () {});
        },
      );
    });

    tearDown(() async {
      await player.dispose();
    });

    test('ring() plays once at full volume and vibrates', () async {
      await player.ring();
      expect(player.isRinging, isTrue);
      expect(playedVolumes, [1.0]);
      expect(vibrateCalls, 1);
    });

    test('ring() twice does not start a second playback', () async {
      await player.ring();
      await player.ring();
      expect(playedVolumes, [1.0]);
      expect(vibrateCalls, 1);
    });

    test('vibration repeats on every loop', () async {
      await player.ring();
      expect(timerCallbacks, hasLength(1));
      // Simulate two loops passing.
      timerCallbacks.single();
      timerCallbacks.single();
      expect(vibrateCalls, 3); // once at start + once per loop
    });

    test('stop() ends ringing and is safe to call twice', () async {
      await player.ring();
      await player.stop();
      expect(player.isRinging, isFalse);
      expect(stopCalls, 1);
      await player.stop();
      expect(stopCalls, 2);
    });

    test('ring() again after stop() starts a fresh ring', () async {
      await player.ring();
      await player.stop();
      await player.ring();
      expect(playedVolumes, [1.0, 1.0]);
      expect(player.isRinging, isTrue);
    });

    test('a failed playback never throws and never claims ringing',
        () async {
      final failing = CallRingtonePlayer(
        playRing: ({required double volume}) async {
          throw StateError('no audio device');
        },
        stopRing: () async {},
        vibrate: () async {},
        createTimer: (duration, callback) =>
            Timer(const Duration(days: 1), () {}),
      );
      await failing.ring();
      expect(failing.isRinging, isFalse);
      await failing.dispose();
    });
  });
}
