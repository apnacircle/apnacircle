import 'package:apnacircle/core/call_signaling.dart';
import 'package:apnacircle/screens/call_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Calls — v0.6.34 faults #1, #2, #4, #8.
///
/// Live two-phone audio/video CANNOT be tested in this suite (no
/// second phone, no mic/camera, no network peer connection), so
/// there is deliberately no test that fakes one. What IS tested
/// here is the logic that was actually changed: the mesh
/// offer-direction rule, the speaker default, the outgoing-title
/// name rule, the call-button enable rule, and — as a widget test
/// — that the outgoing (dialing) screen really renders centered
/// on the caller's phone (the screenshot showed it stuck left).
void main() {
  group('mesh offer direction — shouldOfferTo (v0.6.34 #1/#2)', () {
    test('the smaller uid offers, the larger one answers', () {
      expect(shouldOfferTo('aaa', 'zzz'), isTrue);
      expect(shouldOfferTo('zzz', 'aaa'), isFalse);
    });

    test('exactly one offerer per pair — never both, never none', () {
      // For any two different uids, one direction offers and the
      // other does not: one offer per pair, never two connections.
      for (final pair in [
        ('alice', 'bob'),
        ('bob', 'alice'),
        ('uid-1', 'uid-2'),
        ('uid-2', 'uid-1'),
      ]) {
        expect(
          shouldOfferTo(pair.$1, pair.$2) !=
              shouldOfferTo(pair.$2, pair.$1),
          isTrue,
          reason: '${pair.$1} vs ${pair.$2}',
        );
      }
    });

    test('a uid never offers to itself', () {
      expect(shouldOfferTo('same', 'same'), isFalse);
    });

    test('the rule is by uid order, not by who called', () {
      // Caller "zzz" calling callee "aaa": the CALLEE (smaller
      // uid) offers — the caller must not offer too.
      expect(shouldOfferTo('zzz', 'aaa'), isFalse);
      expect(shouldOfferTo('aaa', 'zzz'), isTrue);
    });
  });

  group('mesh offer payloads (v0.6.34 #1/#2)', () {
    test('an offer from a non-caller participant keeps its from', () {
      final payload = sdpPayload(sdp: 'v=0\r\n...', type: 'offer', from: 'aaa');
      final parsed = parseSdpPayload(payload);
      expect(parsed, isNotNull);
      expect(parsed!.from, 'aaa');
      expect(parsed.type, 'offer');
    });

    test('an answer carries no from — its map key IS the answerer', () {
      final payload = sdpPayload(sdp: 'v=0\r\n...', type: 'answer');
      final parsed = parseSdpPayload(payload);
      expect(parsed, isNotNull);
      expect(parsed!.from, isNull);
      expect(parsed.type, 'answer');
    });
  });

  group('speakerphone default — speakerphoneDefaultFor (v0.6.34 #1)', () {
    test('video starts on speaker, audio starts on earpiece', () {
      expect(speakerphoneDefaultFor(CallType.video), isTrue);
      expect(speakerphoneDefaultFor(CallType.audio), isFalse);
    });
  });

  group('outgoing title names — outgoingTitleUids (v0.6.34 #4b)', () {
    CallInfo callWith(Map<String, String> participants) => CallInfo(
          id: 'call-1',
          circleId: 'circle-1',
          from: 'mujahid',
          fromName: 'Mujahid',
          type: CallType.audio,
          state: CallState.ringing,
          participants: participants,
          createdAt: 1000,
        );

    test('Mujahid calling Sidra: title shows only Sidra', () {
      final call = callWith({'mujahid': 'joined', 'sidra': 'invited'});
      expect(outgoingTitleUids(call, 'mujahid'), ['sidra']);
    });

    test('Sidra calling Mujahid: title shows only Mujahid', () {
      final call = callWith({'sidra': 'joined', 'mujahid': 'invited'});
      expect(outgoingTitleUids(call, 'sidra'), ['mujahid']);
    });

    test('group call: title shows the other participants, not me', () {
      final call = callWith({
        'mujahid': 'joined',
        'sidra': 'invited',
        'ali': 'invited',
      });
      expect(
        outgoingTitleUids(call, 'mujahid'),
        containsAll(['sidra', 'ali']),
      );
      expect(outgoingTitleUids(call, 'mujahid'), isNot(contains('mujahid')));
    });

    test('my own name never appears, even as the caller', () {
      final call = callWith({'mujahid': 'joined', 'sidra': 'invited'});
      expect(outgoingTitleUids(call, 'mujahid'), isNot(contains('mujahid')));
    });
  });

  group('call buttons — callButtonsEnabled (v0.6.34 #8)', () {
    test('enabled when a member is selected and no call is running', () {
      expect(
        callButtonsEnabled(hasSelection: true, inCall: false),
        isTrue,
      );
    });

    test('disabled with no member selected — the dead-button case', () {
      expect(
        callButtonsEnabled(hasSelection: false, inCall: false),
        isFalse,
      );
    });

    test('disabled while already in a call', () {
      expect(
        callButtonsEnabled(hasSelection: true, inCall: true),
        isFalse,
      );
    });
  });

  group('outgoing call view — centered (v0.6.34 #4a)', () {
    testWidgets('avatar, name, status and Cancel sit in the middle',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: OutgoingCallView(
            names: 'Sidra',
            statusText: 'Calling... (audio)',
            cancelLabel: 'Cancel',
            onCancel: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final centerX = tester.getSize(find.byType(Scaffold)).width / 2;
      // The big avatar (radius 48) — not the Cancel button's
      // small one (radius 28).
      final avatar = find.byWidgetPredicate(
        (w) => w is CircleAvatar && w.radius == 48,
      );
      expect(tester.getCenter(avatar).dx, closeTo(centerX, 1.0));
      expect(tester.getCenter(find.text('Sidra')).dx, closeTo(centerX, 1.0));
      expect(
        tester.getCenter(find.text('Calling... (audio)')).dx,
        closeTo(centerX, 1.0),
      );
      final cancelButton = find.byWidgetPredicate(
        (w) => w is CircleAvatar && w.radius == 28,
      );
      expect(tester.getCenter(cancelButton).dx, closeTo(centerX, 1.0));
      expect(tester.getCenter(find.text('Cancel')).dx, closeTo(centerX, 1.0));

      // The name text itself is center-aligned, so a long group
      // name wraps in the middle instead of running off the left.
      expect(
        tester.widget<Text>(find.text('Sidra')).textAlign,
        TextAlign.center,
      );
    });

    testWidgets('group names render, Cancel is active', (tester) async {
      var cancelled = false;
      await tester.pumpWidget(
        MaterialApp(
          home: OutgoingCallView(
            names: 'Sidra, Ali',
            statusText: 'Calling... (video)',
            cancelLabel: 'Cancel',
            onCancel: () => cancelled = true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Sidra, Ali'), findsOneWidget);
      expect(find.text('Calling... (video)'), findsOneWidget);
      // The avatar shows the first name's initial.
      expect(find.text('S'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.call_end));
      await tester.pump();
      expect(cancelled, isTrue);
    });
  });
}
