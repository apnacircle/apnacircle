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
/// v0.6.41 (user-reported 5 Dec 2026 — the bell NEVER stopped):
/// the old `ring()` cancelled the pending 4-second stop and
/// started a FRESH 4-second window on every re-trigger, so
/// re-triggers arriving faster than every 4 s (RTDB `onChildAdded`
/// replays on reconnect, minute-bucket rollover in the dedupe)
/// kept the bell ringing forever. NEW RULE, hard cap: one ring =
/// max 4 seconds — a re-trigger while the bell is already ringing
/// is DROPPED entirely (no new timer, no new playback); the bell
/// stops at the original 4-second mark. A new alert AFTER the
/// bell stopped rings fresh. The replay/dedupe guards in
/// `NotificationService.showAlertFromEvent` (stale-event drop +
/// seen event ids) are the other half of the same fix.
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
/// exactly 4 s, a re-ring while ringing is dropped so one ring
/// never lasts longer than 4 s — v0.6.41) is verifiable without a
/// speaker.
///
/// v0.6.41: [onRingingChanged] fires whenever [isRinging] flips
/// (bell starts / stops), so the owner (NotificationService) can
/// rebuild its stop-button UI without polling. It is a settable
/// field (not a constructor-only callback) because the service
/// also accepts an injected player in tests.
class AlertSoundPlayer {
  AlertSoundPlayer({
    Future<void> Function({required double volume})? playBell,
    Future<void> Function()? stopBell,
    Timer Function(Duration duration, void Function() callback)?
        createTimer,
    this.onRingingChanged,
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

  /// Fires whenever [isRinging] flips (bell starts / stops).
  /// Set by NotificationService so its stop button appears while
  /// the bell rings and hides the moment it stops (v0.6.41).
  void Function()? onRingingChanged;

  Timer? _stopTimer;

  /// True while the bell is currently ringing.
  bool get isRinging => _stopTimer != null;

  /// Ring the bell for [AlertSound.duration] at full volume.
  /// HARD CAP (v0.6.41): if it is already ringing, a re-trigger
  /// is IGNORED entirely — the stop timer is NOT cancelled and NO
  /// new timer is started, so the bell stops at the original
  /// 4-second mark no matter how many re-triggers arrive. (The
  /// old code restarted the 4-second window on every re-trigger,
  /// so replays kept the bell ringing forever — user-reported
  /// 5 Dec 2026.) Once the bell has stopped, a new ring starts
  /// a fresh 4-second ring as before.
  Future<void> ring() async {
    if (_stopTimer != null) return;
    try {
      await _playBell(volume: AlertSound.volume);
    } catch (e) {
      // A bell that fails to start must never break the alert
      // itself (the notification + banner still go out).
      _stopTimer = null;
      return;
    }
    _stopTimer = _createTimer(AlertSound.duration, () {
      unawaited(stop());
    });
    onRingingChanged?.call();
  }

  /// Stop the bell immediately (e.g. on dispose, or the user's
  /// "Stop bell" tap — v0.6.41). Fires [onRingingChanged] only
  /// when the bell was actually ringing.
  Future<void> stop() async {
    final wasRinging = _stopTimer != null;
    _stopTimer?.cancel();
    _stopTimer = null;
    try {
      await _stopBell();
    } catch (_) {
      // Stopping is best-effort; never throw out of the alert path.
    }
    if (wasRinging) onRingingChanged?.call();
  }

  /// Cancel any pending stop and release the player. Safe to call
  /// twice.
  Future<void> dispose() async {
    await stop();
    await _player?.dispose();
    _player = null;
  }
}
