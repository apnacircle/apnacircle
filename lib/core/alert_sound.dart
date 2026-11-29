/// In-app SOS/alert bell (v0.6.34).
///
/// ROOT CAUSE (fault #3, user-reported 29 Nov 2026): an SOS/alert
/// arriving while the app was open made NO sound at all — only a
/// red SnackBar and the bell-icon badge. The only sound the app had
/// was the notification-channel siren (`res/raw/sos_alert.wav`,
/// v0.6.17), and that sound is owned by the Android notification
/// channel: it plays when the system posts the notification, on the
/// notification stream, and only for as long as the channel sound
/// lasts (3 s). In the foreground the posted notification is easy
/// to miss — a brief shade entry, no heads-up takeover for
/// non-SOS alerts — and nothing in the app itself ever played a
/// sound. So the user staring at (or away from) the open app heard
/// nothing.
///
/// FIX: play the bell IN the app, through the same audio player
/// the chat screen already uses for voice notes (`audioplayers`,
/// `AudioPlayer` — see `chat_screen.dart`), at full player volume
/// (1.0) for exactly 4 seconds. The sound is the existing 3-second
/// hi-lo siren, copied byte-for-byte to a Flutter asset
/// (`assets/sounds/sos_alert.wav`) and looped, stopped after 4 s —
/// so the ring lasts the full 4 seconds the user asked for, on top
/// of (not instead of) the notification-channel siren, which still
/// covers the background/killed case.
///
/// SCOPE: alerts/SOS only. The chat path (`showChatMessage`) never
/// touches this player — see [AlertSound.shouldRingFor], which is
/// false for `'chat'`. The single choke point is
/// `NotificationService.showAlert`, which both delivery paths
/// funnel through (foreground FCM in `onMessage`, and the live
/// RTDB circle-event listener in `home_map_screen.dart`), so one
/// call there rings once per alert — the 60-second dedupe in
/// `showAlert` still applies, so an alert delivered twice (FCM +
/// RTDB) rings once, not twice.
///
/// HONEST LIMITS:
/// * `volume 1.0` is full *player* volume on the media stream —
///   it cannot override the phone's media volume, silent mode or
///   Do Not Disturb. The channel siren (notification stream) is
///   the back-up for the background case.
/// * A real audible bell cannot be verified in `flutter test` —
///   there is no speaker in the test harness. Tests cover the
///   trigger logic, constants and the play/stop sequencing with a
///   fake player; the actual sound needs a live-device check.
library;

import 'dart:async';

import 'package:audioplayers/audioplayers.dart';

/// Constants + routing decision for the alert bell. Pure logic,
/// unit-testable without any plugin.
class AlertSound {
  /// How long the bell rings for one alert: 4 seconds, as the
  /// user asked (29 Nov 2026).
  static const Duration duration = Duration(seconds: 4);

  /// Full player volume (1.0 = the loudest the player can play).
  static const double volume = 1.0;

  /// Flutter asset for the bell — byte-identical copy of the
  /// v0.6.17 channel siren `android/app/src/main/res/raw/
  /// sos_alert.wav` (3 s hi-lo siren, looped to fill 4 s).
  static const String assetPath = 'sounds/sos_alert.wav';

  /// True when an arriving event of [type] must ring the in-app
  /// bell. Every alert type rings (SOS, low battery, phone off,
  /// internet/location off, SIM changed, protection off, and any
  /// future alert type); plain chat messages never do — they have
  /// their own normal chat notification sound.
  static bool shouldRingFor(String type) =>
      type.isNotEmpty && type != 'chat';
}

/// Plays the alert bell: the siren asset, looped, at full volume,
/// stopped after [AlertSound.duration].
///
/// The real playback (default) uses a dedicated [AudioPlayer] —
/// the same package the chat screen uses for voice notes. For
/// tests, [playBell]/[stopBell]/[createTimer] can be replaced with
/// fakes, so the sequencing (play once at full volume, stop after
/// exactly 4 s, re-ring restarts the 4-second window instead of
/// stacking a second playback) is verifiable without a speaker.
class AlertSoundPlayer {
  AlertSoundPlayer({
    Future<void> Function({required double volume})? playBell,
    Future<void> Function()? stopBell,
    Timer Function(Duration duration, void Function() callback)?
        createTimer,
  }) : _createTimer = createTimer ?? Timer.new {
    if (playBell == null || stopBell == null) {
      final player = AudioPlayer();
      _player = player;
      _playBell = ({required double volume}) async {
        await player.setVolume(volume);
        await player.setReleaseMode(ReleaseMode.loop);
        await player.play(AssetSource(AlertSound.assetPath));
      };
      _stopBell = () async {
        await player.stop();
      };
    } else {
      _playBell = playBell;
      _stopBell = stopBell;
    }
  }

  AudioPlayer? _player;
  late final Future<void> Function({required double volume}) _playBell;
  late final Future<void> Function() _stopBell;
  final Timer Function(Duration duration, void Function() callback)
      _createTimer;

  Timer? _stopTimer;

  /// True while the bell is currently ringing.
  bool get isRinging => _stopTimer != null;

  /// Ring the bell for [AlertSound.duration] at full volume.
  /// If it is already ringing (a second, different alert arrived
  /// inside the 4-second window), the playback keeps going and
  /// the stop is pushed out to a fresh 4 seconds — never two
  /// overlapping playbacks.
  Future<void> ring() async {
    if (_stopTimer == null) {
      try {
        await _playBell(volume: AlertSound.volume);
      } catch (e) {
        // A bell that fails to start must never break the alert
        // itself (the notification + banner still go out).
        _stopTimer = null;
        return;
      }
    }
    _stopTimer?.cancel();
    _stopTimer = _createTimer(AlertSound.duration, () {
      unawaited(stop());
    });
  }

  /// Stop the bell immediately (e.g. on dispose).
  Future<void> stop() async {
    _stopTimer?.cancel();
    _stopTimer = null;
    try {
      await _stopBell();
    } catch (_) {
      // Stopping is best-effort; never throw out of the alert path.
    }
  }

  /// Cancel any pending stop and release the player. Safe to call
  /// twice.
  Future<void> dispose() async {
    await stop();
    await _player?.dispose();
    _player = null;
  }
}
