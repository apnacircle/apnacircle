/// In-app incoming-call ringtone (v0.6.37).
///
/// ROOT CAUSE (fault #3, user-reported 29 Nov 2026, re-reported
/// after the v0.6.34 fix): an incoming call made NO sound at all
/// on the receiver's phone. The only sound the call path had was
/// the one-shot 3-second notification-channel siren posted by
/// `NotificationService.showIncomingCall` — gated on the local
/// notifications plugin being ready, played once, never repeated
/// — and NOTHING in the app itself ever rang. When the app was
/// open (the normal case — the receiver is looking at the phone),
/// the incoming-call screen appeared in total silence: no ring,
/// no vibration, so the receiver never knew a call was coming.
/// The v0.6.34 SOS bell (`AlertSoundPlayer`) was wired only into
/// `showAlert`; the call path never touched it.
///
/// FIX: ring IN the app, through the same audio player the SOS
/// bell uses (`audioplayers`), with a DISTINCT ringtone — a
/// two-tone phone ring (`assets/sounds/call_ringtone.wav`, 3 s
/// loop), NOT the SOS siren — at full player volume, looped until
/// the call is answered, declined, missed, or ended, with a
/// vibration on every loop. The notification-channel siren still
/// covers the background/killed case.
///
/// SCOPE: incoming calls only. The caller hears no dial tone in
/// this version (they see "Calling..." on screen) — that is a
/// possible follow-up, not part of this fix.
///
/// HONEST LIMITS (same as the SOS bell):
/// * `volume 1.0` is full *player* volume on the media stream —
///   it cannot override the phone's media volume, silent mode or
///   Do Not Disturb. The channel siren (notification stream) is
///   the back-up for the background case.
/// * A real audible ring cannot be verified in `flutter test` —
///   there is no speaker in the test harness. Tests cover the
///   trigger logic, constants and the ring/stop sequencing with a
///   fake player; the actual sound needs a live-device check.
library;

import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

/// Constants for the incoming-call ringtone. Pure logic,
/// unit-testable without any plugin.
class CallRingtone {
  /// One loop of the ringtone: 3 seconds (two-tone ring-ring,
  /// then silence to the end of the loop).
  static const Duration loopDuration = Duration(seconds: 3);

  /// Full player volume (1.0 = the loudest the player can play).
  static const double volume = 1.0;

  /// Flutter asset for the ringtone — a two-tone phone ring
  /// synthesized for v0.6.37 (NOT the SOS siren: a call must
  /// never sound like an emergency).
  static const String assetPath = 'sounds/call_ringtone.wav';
}

/// Plays the incoming-call ringtone: the ring asset, looped, at
/// full volume, with a vibration on every loop, until [stop] is
/// called.
///
/// The real playback (default) uses a dedicated [AudioPlayer].
/// For tests, [playRing]/[stopRing]/[vibrate]/[createTimer] can
/// be replaced with fakes, so the sequencing (ring once at full
/// volume, vibrate per loop, stop on accept/decline/timeout/end)
/// is verifiable without a speaker.
class CallRingtonePlayer {
  CallRingtonePlayer({
    Future<void> Function({required double volume})? playRing,
    Future<void> Function()? stopRing,
    Future<void> Function()? vibrate,
    Timer Function(Duration duration, void Function() callback)?
        createTimer,
  }) : _createTimer = createTimer ?? Timer.new {
    if (playRing == null || stopRing == null) {
      final player = AudioPlayer();
      _player = player;
      _playRing = ({required double volume}) async {
        await player.setVolume(volume);
        await player.setReleaseMode(ReleaseMode.loop);
        await player.play(AssetSource(CallRingtone.assetPath));
      };
      _stopRing = () async {
        await player.stop();
      };
    } else {
      _playRing = playRing;
      _stopRing = stopRing;
    }
    _vibrate = vibrate ?? (() async {
          try {
            await HapticFeedback.vibrate();
          } catch (_) {
            // A phone without a vibrator must never break ringing.
          }
        });
  }

  AudioPlayer? _player;
  late final Future<void> Function({required double volume}) _playRing;
  late final Future<void> Function() _stopRing;
  late final Future<void> Function() _vibrate;
  final Timer Function(Duration duration, void Function() callback)
      _createTimer;

  Timer? _vibrateTimer;
  bool _ringing = false;

  /// True while the ringtone is currently ringing.
  bool get isRinging => _ringing;

  /// Start ringing (looped) at full volume, with a vibration on
  /// every loop. Calling it while already ringing is a no-op —
  /// never two overlapping playbacks. The flag is set
  /// synchronously, before the first await, so two concurrent
  /// calls cannot both start a playback.
  Future<void> ring() async {
    if (_ringing) return;
    _ringing = true;
    try {
      await _playRing(volume: CallRingtone.volume);
    } catch (e) {
      // A ringtone that fails to start must never break the call
      // itself (the incoming screen still shows).
      _ringing = false;
      return;
    }
    try {
      await _vibrate();
    } catch (_) {
      // Vibration is best-effort; the ringtone still plays.
    }
    _vibrateTimer = _createTimer(CallRingtone.loopDuration, () {
      unawaited(_vibrate());
    });
  }

  /// Stop the ringtone immediately (accept / decline / timeout /
  /// end). Safe to call when not ringing.
  Future<void> stop() async {
    _ringing = false;
    _vibrateTimer?.cancel();
    _vibrateTimer = null;
    try {
      await _stopRing();
    } catch (_) {
      // Stopping is best-effort; never throw out of the call path.
    }
  }

  /// Cancel any pending vibration and release the player. Safe to
  /// call twice.
  Future<void> dispose() async {
    await stop();
    await _player?.dispose();
    _player = null;
  }
}
