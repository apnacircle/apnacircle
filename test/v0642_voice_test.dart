// v0.6.42 tests — chat voice notes rebuilt as tap-to-record +
// tap-to-send (user-reported 5 Dec 2026, live test: the app's
// biggest problem now).
//
// The user's report: voice notes usually did NOT send. Sometimes
// they went, sometimes the mic button did not even register the
// tap, sometimes releasing the button did not release. And the
// mic button looked inactive — blurred, thin, like a disabled
// button. His exact requirement: tap the mic once → recording
// starts at once; the moment recording starts the mic is
// REPLACED by the Send option (same as the message send button);
// the user records as long as they want, then taps Send and the
// recording goes. The mic must look like a proper ACTIVE button.
//
// Root causes (verified in code before fixing):
// 1. The mic was HOLD-to-record via GestureDetector
//    (onLongPressStart/onLongPressEnd/onLongPressCancel). A
//    long-press needs ~500 ms before it fires — taps shorter
//    than that never started ("click hi nahi hota") — and
//    release/cancel was flaky (a finger sliding off cancelled
//    and silently discarded the recording — "release hi nahi
//    hota").
// 2. The idle mic rendered as CircleAvatar(backgroundColor: null)
//    + thin white Icons.mic_none — a white outline icon on
//    transparent = looks disabled/blurred, exactly as reported.
// 3. Send only appeared after release, in the review banner.
//
// Fix (v0.6.42): no long-press anywhere in this flow — a tap
// starts recording at once; the trailing button becomes the
// SAME sunset-gradient send circle the moment recording starts;
// tapping Send stops the recorder and sends through the existing
// send path (failed upload falls back to the review banner with
// the recording kept, so Send can be retried); the idle mic is
// a solid gradient circle with a bold filled white mic.
//
// HONEST LIMIT: a real audible recording cannot be verified in
// `flutter test` — no mic in the harness. These tests use fake
// services and pin the trigger/send/cancel logic and the button
// states; the actual mic + send needs a live-device check.
import 'dart:async';
import 'dart:io';

import 'package:apnacircle/core/alert_sound.dart';
import 'package:apnacircle/core/chat_paging.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/core/media_share.dart';
import 'package:apnacircle/models/chat_message.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/screens/chat_screen.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/chat_delete_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/media_service.dart';
import 'package:apnacircle/services/notification_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/services/voice_message_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'office_hours_test_helper.dart';

class _FakeSync extends SyncService {
  _FakeSync() : super(AuthService());

  int sendMediaCalls = 0;
  bool sendMediaResult = true;

  @override
  bool get isAvailable => true;

  @override
  String? get uid => 'me';

  @override
  String? get activeCircleId => 'c-chat';

  @override
  void subscribeChat(
    String circleId,
    void Function(List<ChatMessage>) onData, {
    int limit = chatPageSize,
  }) {}

  @override
  Future<int> pruneOldChatMessages(String circleId) async => 0;

  @override
  String newChatMessageKey(String circleId) => 'msg-test';

  @override
  Future<bool> sendMediaMessage(String circleId, ChatMessage msg) async {
    sendMediaCalls++;
    return sendMediaResult;
  }
}

class _FakeFamily extends FamilyService {
  final Member mine;

  _FakeFamily(this.mine);

  @override
  Member? get myMember => mine;

  @override
  List<Member> get members => [mine];
}

class _FakeMedia extends MediaService {
  _FakeMedia(super.sync);

  int uploadCalls = 0;
  (String?, String?) uploadResult =
      ('https://fake.cloudinary/voice.m4a', null);

  @override
  Future<(String?, String?)> uploadMedia({
    required File file,
    required MediaType type,
    required String fileName,
    bool isUrdu = false,
  }) async {
    uploadCalls++;
    return uploadResult;
  }
}

class _FakeVoice extends VoiceMessageService {
  int startCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;
  File? _file;

  /// When set, stopRecording returns this instead of the recorded
  /// file (used for the too-short test).
  (File?, String?)? stopResultOverride;

  @override
  Future<(File?, String?)> startRecording({bool isUrdu = false}) async {
    startCalls++;
    // A REAL temp file: the send path calls file.length() after
    // a successful upload, so a non-existent path would throw.
    // Synchronous creation on purpose: an async write would
    // only complete on the real event loop, which the test
    // pumps never advance — the recording would never appear
    // to start (banner missing) even though startCalls is 1.
    _file = File(
      '${Directory.systemTemp.path}/fake_voice_${DateTime.now().millisecondsSinceEpoch}.m4a',
    )
      ..createSync(recursive: true)
      ..writeAsBytesSync([0, 1, 2, 3]);
    return (_file, null);
  }

  @override
  Future<(File?, String?)> stopRecording({bool isUrdu = false}) async {
    stopCalls++;
    if (stopResultOverride != null) return stopResultOverride!;
    return (_file, null);
  }

  @override
  Future<void> cancelRecording() async {
    cancelCalls++;
  }
}

void main() {
  group('v0.6.42 — tap-to-record + tap-to-send (widget tests)', () {
    late _FakeSync sync;
    late _FakeFamily family;
    late _FakeMedia media;
    late _FakeVoice voice;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      sync = _FakeSync();
      family = _FakeFamily(const Member(
        id: 'me',
        name: 'Me',
        phone: '03001234567',
        role: 'parent',
      ));
      media = _FakeMedia(sync);
      voice = _FakeVoice();
    });

    Future<void> pumpChat(WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      // ChatScreen builds a real AudioPlayer for voice playback;
      // no platform player exists in tests, so the global channel
      // answers null (same guard as the v0.6.41 harness).
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('xyz.luan/audioplayers.global'),
        (call) async => null,
      );
      final notifications = NotificationService(
        sync,
        alertSound: AlertSoundPlayer(
          playBell: ({required double volume}) async {},
          stopBell: () async {},
          createTimer: (duration, callback) =>
              Timer(const Duration(days: 365), () {}),
        ),
      );
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => LanguageService()),
            ChangeNotifierProvider.value(value: AuthService()),
            // Explicit type parameters: the fakes are subclasses,
            // and Provider looks up by exact type — an inferred
            // Provider<_FakeSync> would never match a
            // context.read<SyncService>().
            ChangeNotifierProvider<SyncService>.value(value: sync),
            ChangeNotifierProvider<FamilyService>.value(value: family),
            ChangeNotifierProvider.value(
              value: testOfficeHours(sync: sync, family: family),
            ),
            ChangeNotifierProvider.value(value: notifications),
            ChangeNotifierProvider.value(
              value: ChatDeleteService(family: family),
            ),
            Provider<MediaService>.value(value: media),
            Provider<VoiceMessageService>.value(value: voice),
          ],
          // ChatScreen is a tab inside Home's Scaffold in the app,
          // so it builds no Scaffold of its own — wrap it here or
          // the TextField finds no Material ancestor.
          child: const MaterialApp(home: Scaffold(body: ChatScreen())),
        ),
      );
      // No pumpAndSettle: the recording timer is periodic, and the
      // chat screen keeps timers running.
      await tester.pump();
      await tester.pump();
    }

    /// Tap the mic and let the (fake) recorder start.
    Future<void> tapMic(WidgetTester tester) async {
      await tester.tap(find.widgetWithIcon(IconButton, Icons.mic));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('tap mic → recording starts at once (service start '
        'called, recording banner shown)', (tester) async {
      await pumpChat(tester);
      await tapMic(tester);
      expect(voice.startCalls, 1);
      expect(find.textContaining('Recording'), findsOneWidget);
    });

    testWidgets('a quick tap (no hold) starts recording — no '
        '500 ms long-press delay', (tester) async {
      await pumpChat(tester);
      await tester.tap(find.widgetWithIcon(IconButton, Icons.mic));
      // One pump only: the recording starts on the tap itself,
      // not after any hold duration.
      await tester.pump();
      expect(voice.startCalls, 1);
      expect(find.textContaining('Recording'), findsOneWidget);
    });

    testWidgets('while recording, the trailing button is Send, '
        'NOT the mic', (tester) async {
      await pumpChat(tester);
      await tapMic(tester);
      expect(find.widgetWithIcon(IconButton, Icons.send), findsOneWidget);
      expect(find.widgetWithIcon(IconButton, Icons.mic), findsNothing);
    });

    testWidgets('while recording, the voice Send wins over the '
        'text send even if text was typed', (tester) async {
      await pumpChat(tester);
      await tapMic(tester);
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      // Still the voice Send (one send button), no mic button.
      expect(find.widgetWithIcon(IconButton, Icons.send), findsOneWidget);
      expect(find.widgetWithIcon(IconButton, Icons.mic), findsNothing);
    });

    testWidgets('tap Send while recording → recorder stopped AND '
        'message sent', (tester) async {
      await pumpChat(tester);
      await tapMic(tester);
      await tester.tap(find.widgetWithIcon(IconButton, Icons.send));
      await tester.pump();
      await tester.pump();
      // The send path awaits file.length() after a successful
      // upload — real async file I/O that the FakeAsync test
      // zone stalls (same runAsync idiom as v0641). One
      // real-time window lets it finish; then a pump rebuilds.
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();
      expect(voice.stopCalls, 1);
      expect(media.uploadCalls, 1);
      expect(sync.sendMediaCalls, 1);
      // Back to idle: mic is back, no review banner left behind.
      expect(find.widgetWithIcon(IconButton, Icons.mic), findsOneWidget);
      expect(find.byIcon(Icons.play_circle_fill), findsNothing);
      // The 'Sent.' SnackBar is NOT asserted here: it queues
      // behind the 'Sending…' SnackBar, and the queued SnackBar
      // never surfaces in the FakeAsync test zone (verified —
      // 'Sending…' dismisses under stepped time but the queued
      // one never appears). The send itself is proven by the
      // three call counts above.
    });

    testWidgets('upload fails on Send → review banner keeps the '
        'recording so Send can be retried', (tester) async {
      media.uploadResult = (null, 'Upload failed — please try again.');
      await pumpChat(tester);
      await tapMic(tester);
      await tester.tap(find.widgetWithIcon(IconButton, Icons.send));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(voice.stopCalls, 1);
      expect(media.uploadCalls, 1);
      // The failed-upload fallback (v0.6.34): review banner with
      // play preview + a Send button to retry.
      expect(find.byIcon(Icons.play_circle_fill), findsOneWidget);
      expect(find.text('Send'), findsOneWidget);
    });

    testWidgets('Cancel while recording → recording discarded, '
        'back to idle mic', (tester) async {
      await pumpChat(tester);
      await tapMic(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump();
      expect(voice.cancelCalls, 1);
      expect(voice.stopCalls, 0);
      expect(media.uploadCalls, 0);
      expect(find.textContaining('Recording'), findsNothing);
      expect(find.widgetWithIcon(IconButton, Icons.mic), findsOneWidget);
    });

    testWidgets('too-short recording on Send → plain-words reason, '
        'no send, no crash', (tester) async {
      voice.stopResultOverride =
          (null, 'Recording too short — tap the mic and try again.');
      await pumpChat(tester);
      await tapMic(tester);
      await tester.tap(find.widgetWithIcon(IconButton, Icons.send));
      await tester.pump();
      await tester.pump();
      expect(voice.stopCalls, 1);
      expect(media.uploadCalls, 0);
      expect(sync.sendMediaCalls, 0);
      expect(
        find.text('Recording too short — tap the mic and try again.'),
        findsOneWidget,
      );
      // No review banner, mic back to idle — chat state intact.
      expect(find.byIcon(Icons.play_circle_fill), findsNothing);
      expect(find.widgetWithIcon(IconButton, Icons.mic), findsOneWidget);
    });

    testWidgets('idle mic renders ACTIVE: filled mic, never the '
        'thin mic_none outline, on the sunset gradient', (tester) async {
      await pumpChat(tester);
      expect(find.byIcon(Icons.mic), findsOneWidget);
      expect(find.byIcon(Icons.mic_none), findsNothing);
      expect(
        find.ancestor(
          of: find.widgetWithIcon(IconButton, Icons.mic),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration as BoxDecoration).gradient != null,
          ),
        ),
        findsOneWidget,
      );
    });
  });

  group('v0.6.42 — tap-toggle sequence at the flow level', () {
    test('idle → recording (tap) → review (Send-tap stop) → '
        'sending → idle', () {
      final flow = VoiceSendFlow();
      expect(flow.startRecording(), isTrue);
      expect(flow.isRecording, isTrue);
      expect(
        flow.finishRecording(
          stoppedOk: true,
          tooShort: false,
          seconds: 5,
        ),
        isTrue,
      );
      expect(flow.state, VoiceSendState.review);
      expect(flow.canSend, isTrue);
      expect(flow.beginSend(), isTrue);
      expect(flow.sendSucceeded(), isTrue);
      expect(flow.state, VoiceSendState.idle);
    });
  });
}
