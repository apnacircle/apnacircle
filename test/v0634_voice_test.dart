// v0.6.34 tests — fault #7: chat voice message had no send button.
//
// The old flow (v0.6.29–v0.6.41) was hold-to-record, release-to-review:
// the recording banner offered only Cancel, release uploaded straight to
// Firebase Storage, and on the (currently certain) upload failure
// the recording was dropped with only a SnackBar — the user saw
// "recorded fine, no send option, only cancel". The fix is a
// review state after stopping: Send + Cancel + play preview, and
// a failed upload returns to review with the recording kept so
// Send can be retried. These tests cover the pure state machine
// ([VoiceSendFlow]) that drives that UI, plus the too-short
// discard that still applies on stop. v0.6.42: the trigger is now
// tap-to-record / tap-Send-to-stop-and-send (no long-press); the
// transitions below are unchanged, only their trigger names are.
import 'package:apnacircle/core/voice_message.dart';
import 'package:apnacircle/services/voice_message_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('VoiceSendFlow (v0.6.34)', () {
    test('starts idle: no send, no cancel, nothing pending', () {
      final flow = VoiceSendFlow();
      expect(flow.state, VoiceSendState.idle);
      expect(flow.canSend, isFalse);
      expect(flow.canCancel, isFalse);
      expect(flow.hasPendingSend, isFalse);
      expect(flow.isRecording, isFalse);
      expect(flow.isSending, isFalse);
      expect(flow.pendingSeconds, 0);
    });

    test('recording → review on stop: Send AND Cancel both offered',
        () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(flow.isRecording, isTrue);
      // While recording there is nothing finished to send.
      expect(flow.canSend, isFalse);
      expect(flow.canCancel, isTrue);
      expect(
        flow.finishRecording(
          stoppedOk: true,
          tooShort: false,
          seconds: 7,
        ),
        isTrue,
      );
      expect(flow.state, VoiceSendState.review);
      expect(flow.hasPendingSend, isTrue);
      expect(flow.canSend, isTrue);
      expect(flow.canCancel, isTrue);
      expect(flow.pendingSeconds, 7);
    });

    test('too-short recording on stop is discarded: back to idle, '
        'no review, no send', () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(
        flow.finishRecording(
          stoppedOk: false,
          tooShort: true,
          seconds: 0,
        ),
        isFalse,
      );
      expect(flow.state, VoiceSendState.idle);
      expect(flow.hasPendingSend, isFalse);
      expect(flow.canSend, isFalse);
      expect(flow.pendingSeconds, 0);
    });

    test('failed stop on stop is discarded the same way', () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(
        flow.finishRecording(
          stoppedOk: false,
          tooShort: false,
          seconds: 3,
        ),
        isFalse,
      );
      expect(flow.state, VoiceSendState.idle);
      expect(flow.canSend, isFalse);
    });

    test('cancel while recording discards and returns to idle', () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(flow.cancel(), isTrue);
      expect(flow.state, VoiceSendState.idle);
      expect(flow.canSend, isFalse);
    });

    test('cancel in review discards the pending recording', () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(
        flow.finishRecording(
          stoppedOk: true,
          tooShort: false,
          seconds: 4,
        ),
        isTrue,
      );
      expect(flow.cancel(), isTrue);
      expect(flow.state, VoiceSendState.idle);
      expect(flow.hasPendingSend, isFalse);
      expect(flow.pendingSeconds, 0);
    });

    test('send succeeds: review → sending → idle, pending cleared',
        () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(
        flow.finishRecording(
          stoppedOk: true,
          tooShort: false,
          seconds: 5,
        ),
        isTrue,
      );
      expect(flow.beginSend(), isTrue);
      expect(flow.state, VoiceSendState.sending);
      expect(flow.isSending, isTrue);
      expect(flow.sendSucceeded(), isTrue);
      expect(flow.state, VoiceSendState.idle);
      expect(flow.hasPendingSend, isFalse);
      expect(flow.pendingSeconds, 0);
    });

    test('send FAILS (fault #7): sending → review, recording KEPT '
        'so Send can be retried', () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(
        flow.finishRecording(
          stoppedOk: true,
          tooShort: false,
          seconds: 9,
        ),
        isTrue,
      );
      expect(flow.beginSend(), isTrue);
      expect(flow.sendFailed(), isTrue);
      // The fix: back in review, NOT idle — Send is still there.
      expect(flow.state, VoiceSendState.review);
      expect(flow.hasPendingSend, isTrue);
      expect(flow.canSend, isTrue);
      expect(flow.canCancel, isTrue);
      expect(flow.pendingSeconds, 9);
      // And the retry itself is allowed.
      expect(flow.beginSend(), isTrue);
      expect(flow.sendSucceeded(), isTrue);
      expect(flow.state, VoiceSendState.idle);
    });

    test('illegal transitions are refused and change nothing', () {
      final flow = VoiceSendFlow();
      // Send / finish / succeed / fail from idle: all refused.
      expect(flow.beginSend(), isFalse);
      expect(
        flow.finishRecording(
          stoppedOk: true,
          tooShort: false,
          seconds: 2,
        ),
        isFalse,
      );
      expect(flow.sendSucceeded(), isFalse);
      expect(flow.sendFailed(), isFalse);
      expect(flow.cancel(), isFalse);
      expect(flow.state, VoiceSendState.idle);

      // No double recording, no send while recording.
      expect(flow.startRecording(), isTrue);
      expect(flow.startRecording(), isFalse);
      expect(flow.beginSend(), isFalse);
      expect(flow.sendSucceeded(), isFalse);
      expect(flow.state, VoiceSendState.recording);

      // No cancel and no second send while an upload is in flight.
      expect(
        flow.finishRecording(
          stoppedOk: true,
          tooShort: false,
          seconds: 3,
        ),
        isTrue,
      );
      expect(flow.beginSend(), isTrue);
      expect(flow.beginSend(), isFalse);
      expect(flow.startRecording(), isFalse);
      expect(flow.cancel(), isFalse);
      expect(flow.state, VoiceSendState.sending);
    });
  });

  group('too-short discard still applies (v0.6.29 helper)', () {
    test('under 1 second is discarded on stop', () {
      expect(isVoiceMessageTooShort(durationMs: 0), isTrue);
      expect(isVoiceMessageTooShort(durationMs: 999), isTrue);
      expect(isVoiceMessageTooShort(durationMs: 1000), isFalse);
    });
  });
}
