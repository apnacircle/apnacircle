import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../core/voice_message.dart';
import '../l10n/strings.dart';

/// Voice-message recording (v0.6.29) — tap to record, tap Send
/// to stop + send (v0.6.42).
///
/// One [AudioRecorder] per recording (created on start, stopped on
/// stop/cancel), so there is no long-lived native recorder to
/// dispose. Every failure returns a plain-words error string
/// instead of throwing — the UI shows it in a SnackBar, and a
/// widget test (no mic plugin) hits the same path.
///
/// v0.6.42: the old hold-to-record flow is gone. A long-press
/// needs ~500 ms before it fires (short taps never started —
/// "click hi nahi hota") and release/cancel was flaky (a finger
/// sliding off cancelled and silently discarded the recording).
/// Now a tap starts recording at once, the trailing button
/// becomes Send the moment recording starts, and tapping Send
/// stops the recorder and sends. The review state
/// ([VoiceSendFlow.review]) stays as the failed-upload fallback:
/// a failed upload returns there with the recording kept, so
/// Send can be retried (v0.6.34 fix for fault #7 — the old flow
/// dropped the recording on upload failure and left the user
/// with no send option).
///
/// The microphone permission is requested by the recorder itself
/// ([AudioRecorder.hasPermission]); RECORD_AUDIO is already in
/// AndroidManifest.xml (added for calls in v0.6.21).
class VoiceMessageService {
  AudioRecorder? _recorder;
  String? _currentPath;
  int? _startedAtMs;

  /// Start recording to a temp .m4a file. Returns (file, null) on
  /// success, (null, error) when the mic is unavailable or the
  /// permission is denied. The file only exists after [stopRecording].
  Future<(File?, String?)> startRecording({bool isUrdu = false}) async {
    try {
      final recorder = AudioRecorder();
      final ok = await recorder.hasPermission();
      if (!ok) {
        await recorder.dispose();
        return (
          null,
          tr(isUrdu, 'svc_voiceMicPermission'),
        );
      }
      final dir = await getTemporaryDirectory();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final path = '${dir.path}/${voiceMessageFileName(nowMs)}';
      await recorder.start(const RecordConfig(), path: path);
      _recorder = recorder;
      _currentPath = path;
      _startedAtMs = nowMs;
      return (File(path), null);
    } catch (e) {
      return (null, trf(isUrdu, 'svc_voiceRecordingFailed', {'e': e.toString()}));
    }
  }

  /// Stop and return the recorded file, or (null, error). A
  /// recording shorter than [minVoiceMessageMs] is discarded as an
  /// accidental tap — the file is deleted and the caller gets the
  /// plain-words reason.
  Future<(File?, String?)> stopRecording({bool isUrdu = false}) async {
    final recorder = _recorder;
    final path = _currentPath;
    final startedAtMs = _startedAtMs;
    _recorder = null;
    _currentPath = null;
    _startedAtMs = null;
    if (recorder == null || path == null) {
      return (null, tr(isUrdu, 'svc_voiceRecordingFailedPlain'));
    }
    try {
      await recorder.stop();
    } catch (e) {
      await recorder.dispose();
      return (null, trf(isUrdu, 'svc_voiceRecordingFailed', {'e': e.toString()}));
    } finally {
      await recorder.dispose();
    }
    final file = File(path);
    final durationMs = startedAtMs == null
        ? 0
        : DateTime.now().millisecondsSinceEpoch - startedAtMs;
    if (isVoiceMessageTooShort(durationMs: durationMs)) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
      return (null, tr(isUrdu, 'svc_voiceTooShort'));
    }
    if (!await file.exists()) {
      return (null, tr(isUrdu, 'svc_voiceNotSaved'));
    }
    return (file, null);
  }

  /// Discard the in-progress recording (user cancelled).
  Future<void> cancelRecording() async {
    final recorder = _recorder;
    final path = _currentPath;
    _recorder = null;
    _currentPath = null;
    _startedAtMs = null;
    if (recorder == null) return;
    try {
      await recorder.stop();
    } catch (_) {}
    await recorder.dispose();
    if (path != null) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }
}

/// Voice-send flow (v0.6.42) — the pure state machine behind the
/// chat voice UI, so the recording → send transitions are
/// testable without a mic or a widget.
///
/// States:
/// * [VoiceSendState.idle] — nothing recording, nothing pending.
/// * [VoiceSendState.recording] — a tap started it, timer
///   running. Cancel is offered on the recording banner; the
///   trailing Send button stops the recording and sends it.
/// * [VoiceSendState.review] — recording stopped, file kept.
///   Send AND Cancel are both offered; the note can be played
///   back before sending. Reached when a send fails (the
///   recording is kept so Send can be retried) — the v0.6.34
///   fallback for fault #7.
/// * [VoiceSendState.sending] — upload in flight. Cancel is NOT
///   offered (the upload must finish first); on failure the flow
///   returns to [VoiceSendState.review] with the recording kept,
///   so Send can be retried instead of the note being lost.
///
/// Every method returns false when the transition is not allowed
/// from the current state, and leaves the state unchanged.
enum VoiceSendState { idle, recording, review, sending }

class VoiceSendFlow {
  VoiceSendState _state = VoiceSendState.idle;
  int _pendingSeconds = 0;

  VoiceSendState get state => _state;

  /// Length (seconds) of the recording waiting in review, or 0.
  int get pendingSeconds => _pendingSeconds;

  bool get isRecording => _state == VoiceSendState.recording;

  /// True while a finished recording waits for Send / Cancel.
  bool get hasPendingSend => _state == VoiceSendState.review;

  bool get isSending => _state == VoiceSendState.sending;

  /// Send is only offered in review — never while recording
  /// (nothing finished to send) or while an upload is in flight.
  /// The trailing Send button the user sees WHILE recording
  /// stops the recording first and then sends from review
  /// (see [finishRecording] + [beginSend]).
  bool get canSend => _state == VoiceSendState.review;

  /// Cancel is offered while recording and in review, but not
  /// while an upload is in flight.
  bool get canCancel =>
      _state == VoiceSendState.recording || _state == VoiceSendState.review;

  /// Mic tapped: idle → recording. Refused from any other
  /// state (a pending review must be sent or cancelled first).
  bool startRecording() {
    if (_state != VoiceSendState.idle) return false;
    _state = VoiceSendState.recording;
    _pendingSeconds = 0;
    return true;
  }

  /// Send tapped while recording: recording → review (or back
  /// to idle when the stop failed or the recording was too short
  /// to keep — in both cases there is nothing to send, so no
  /// review state). The caller then sends the reviewed file at
  /// once; a failed upload returns to review via [sendFailed].
  bool finishRecording({
    required bool stoppedOk,
    required bool tooShort,
    required int seconds,
  }) {
    if (_state != VoiceSendState.recording) return false;
    if (!stoppedOk || tooShort) {
      _state = VoiceSendState.idle;
      _pendingSeconds = 0;
      return false;
    }
    _state = VoiceSendState.review;
    _pendingSeconds = seconds;
    return true;
  }

  /// Cancel (recording banner, or review banner): back to idle,
  /// recording discarded. Refused while sending.
  bool cancel() {
    if (!canCancel) return false;
    _state = VoiceSendState.idle;
    _pendingSeconds = 0;
    return true;
  }

  /// Send tapped in review: review → sending.
  bool beginSend() {
    if (_state != VoiceSendState.review) return false;
    _state = VoiceSendState.sending;
    return true;
  }

  /// Upload + chat message both succeeded: back to idle.
  bool sendSucceeded() {
    if (_state != VoiceSendState.sending) return false;
    _state = VoiceSendState.idle;
    _pendingSeconds = 0;
    return true;
  }

  /// Upload failed: sending → review, recording KEPT so the
  /// user can tap Send again instead of re-recording. This is
  /// the v0.6.34 fix for fault #7 — the old flow dropped the
  /// recording here and left the user with no send option.
  bool sendFailed() {
    if (_state != VoiceSendState.sending) return false;
    _state = VoiceSendState.review;
    return true;
  }
}
