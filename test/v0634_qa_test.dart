import 'package:apnacircle/core/alerts.dart';
import 'package:apnacircle/core/avatar_letter.dart';
import 'package:apnacircle/core/member_phone.dart';
import 'package:apnacircle/core/time_lock.dart';
import 'package:apnacircle/models/chat_message.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/screens/alerts_screen.dart';
import 'package:apnacircle/screens/call_overlay_screen.dart';
import 'package:apnacircle/services/alert_history_service.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/notification_service.dart';
import 'package:apnacircle/services/sos_sms_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:apnacircle/core/language_service.dart';

/// Full-app QA sweep (v0.6.34) — every fault the audit found that
/// can be pinned by a unit/widget test, so a later change cannot
/// quietly reintroduce it. Faults that need a live phone or a live
/// Firebase project (real call audio, audible bell, SMS delivery,
/// FCM tap routing, OTP transport errors) are covered by code
/// review only and are listed in the QA report.
void main() {
  SharedPreferences.setMockInitialValues({});

  group('avatarLetter — empty names must not crash a screen (QA #1)', () {
    test('empty name -> ?', () {
      expect(avatarLetter(''), '?');
    });

    test('normal name -> first character', () {
      expect(avatarLetter('Ali'), 'A');
      expect(avatarLetter('مujahid'), 'م');
    });
  });

  group('Member.fromJson — a malformed node must not drop a member (QA #1)', () {
    test('missing name / phone / id default to empty, not a throw', () {
      final m = Member.fromJson({'lat': 33.6});
      expect(m.id, '');
      expect(m.name, '');
      expect(m.phone, '');
      expect(avatarLetter(m.name), '?');
    });

    test('present fields still parse', () {
      final m = Member.fromJson({
        'id': 'u1',
        'name': 'Ali',
        'phone': '+923001111111',
      });
      expect(m.name, 'Ali');
      expect(m.phone, '+923001111111');
    });
  });

  group('alert defaults — a fresh member shows ON, not OFF (QA #4)', () {
    test('defaults are ON except autoCall1122, shakeSos, sosSms', () {
      final d = defaultAlertSettings();
      expect(d.length, AlertType.values.length);
      expect(d[AlertType.sos], isTrue);
      expect(d[AlertType.lowBattery], isTrue);
      expect(d[AlertType.autoCall1122], isFalse);
      expect(d[AlertType.shakeSos], isFalse);
      expect(d[AlertType.sosSms], isFalse);
    });

    test('setAlert merges defaults instead of publishing a partial map', () {
      final family = FamilyService();
      family.addMember(const Member(id: 'child', name: 'Bacha', phone: ''));
      // Fresh member: empty alerts map.
      expect(
        family.members.first.alerts[AlertType.lowBattery],
        isNull,
      );
      family.setAlert('child', AlertType.sos, true);
      final alerts = family.members.first.alerts;
      expect(alerts[AlertType.sos], isTrue);
      // The other defaults survived the toggle.
      expect(alerts[AlertType.lowBattery], isTrue);
      expect(alerts[AlertType.phoneOff], isTrue);
      expect(alerts[AlertType.autoCall1122], isFalse);
      expect(alerts[AlertType.shakeSos], isFalse);
    });
  });

  group('AlertsScreen — shows MY alerts with defaults applied (QA #3, #4)', () {
    testWidgets('a fresh member sees SOS ON, not OFF', (tester) async {
      final family = FamilyService();
      family.addMember(const Member(id: 'me', name: 'Mujahid', phone: ''));
      await tester.pumpWidget(
        MaterialApp(
          home: MultiProvider(
            providers: [
              ChangeNotifierProvider<FamilyService>.value(value: family),
              ChangeNotifierProvider<LanguageService>.value(
                value: LanguageService(),
              ),
              // v0.6.41: AlertsScreen watches NotificationService
              // for the ringing-bell stop banner.
              ChangeNotifierProvider<NotificationService>.value(
                value: NotificationService(SyncService(AuthService())),
              ),
            ],
            child: const Scaffold(body: AlertsScreen()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The SOS row's switch is ON even though the member's
      // stored alerts map is empty.
      final sosTile = find.widgetWithText(SwitchListTile, 'SOS');
      expect(sosTile, findsOneWidget);
      final tile = tester.widget<SwitchListTile>(sosTile);
      expect(tile.value, isTrue);
      // The three default-OFF alerts show OFF: scroll each into
      // view (a ListView only builds on-screen rows) and check.
      // (The 12-ON / 3-OFF split itself is pinned at the model
      // level by the defaultAlertSettings test above.)
      for (final offLabel in [
        'SOS by SMS',
        'Shake phone for SOS',
        'Auto-call 1122 on SOS',
      ]) {
        await tester.scrollUntilVisible(
          find.widgetWithText(SwitchListTile, offLabel),
          500,
        );
        await tester.pumpAndSettle();
        final offTile = tester.widget<SwitchListTile>(
          find.widgetWithText(SwitchListTile, offLabel),
        );
        expect(offTile.value, isFalse, reason: offLabel);
      }
    });
  });

  group('SOS SMS recipients — an email is not a mobile number (QA #16)', () {
    Member member(String id, String phone) =>
        Member(id: id, name: id, phone: phone);

    test('a Gmail member (phone field holds an email) is not a recipient', () {
      final to = SosSmsService.recipientsFor(
        members: [
          member('me', '+923001111111'),
          member('gmail', 'someone@gmail.com'),
          member('ali', '+923002222222'),
          member('no-number', ''),
        ],
        senderId: 'me',
      );
      expect(to.map((m) => m.id), ['ali']);
    });

    test('email members are counted as without a number', () {
      expect(
        SosSmsService.countWithoutNumber(
          members: [
            member('me', '+923001111111'),
            member('gmail', 'someone@gmail.com'),
            member('no-number', ''),
          ],
          senderId: 'me',
        ),
        2,
      );
    });
  });

  group('join phone validation — garbage must not reach the parent (QA #17)', () {
    test('letters, too-short numbers and emails are rejected', () {
      expect(validateMemberPhone('abc').number, isNull);
      expect(validateMemberPhone('abc').error, isNotNull);
      expect(validateMemberPhone('123').number, isNull);
      expect(validateMemberPhone('someone@gmail.com').number, isNull);
      expect(validateMemberPhone('').number, isNull);
    });

    test('a real number validates and normalises', () {
      final v = validateMemberPhone('03001234567');
      expect(v.number, isNotNull);
      expect(v.error, isNull);
    });
  });

  group('sendChatMessage — a failed send reports false (QA #22)', () {
    test('unavailable sync (no Firebase here) returns false', () async {
      final sync = SyncService(AuthService());
      expect(sync.isAvailable, isFalse);
      final ok = await sync.sendChatMessage(
        'c1',
        ChatMessage(
          id: '1',
          senderId: 'me',
          senderName: 'Mujahid',
          text: 'hello',
          at: DateTime(2026, 11, 29),
        ),
      );
      expect(ok, isFalse);
    });
  });

  group('alertTypeLabel — Urdu SOS must not show raw "sos" (QA #21)', () {
    test('sos has a label in both languages', () {
      expect(alertTypeLabel('sos', isUrdu: false), 'SOS');
      expect(alertTypeLabel('sos', isUrdu: true), 'SOS');
    });
  });

  group('next-lock / last-seen formatting — no raw DateTime (QA #11, #12)', () {
    test('day + HH:MM compose to "Mon 08:00"', () {
      expect(TimeWindow.dayShort(1), 'Mon');
      expect(TimeWindow.formatMinutes(8 * 60), '08:00');
      expect(TimeWindow.formatMinutes(8 * 60 + 5), '08:05');
    });

    testWidgets('call overlay with no last location says so, never "null"',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ChangeNotifierProvider<LanguageService>.value(
            value: LanguageService(),
            child: const CallOverlayScreen(
              caller: Member(
                id: 'u1',
                name: 'Ali',
                phone: '+923005550103',
                isOnline: false,
                // lastSeen left null: never shared a location.
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 'Location unknown' twice: once as the distance (no
      // location at all) and once as the last-location line.
      expect(find.text('Location unknown'), findsNWidgets(2));
      expect(find.textContaining('null'), findsNothing);
      // And the avatar shows 'A', not a crash.
      expect(find.text('A'), findsWidgets);
    });

    testWidgets('call overlay with a last location shows HH:MM',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ChangeNotifierProvider<LanguageService>.value(
            value: LanguageService(),
            child: CallOverlayScreen(
              caller: Member(
                id: 'u1',
                name: 'Ali',
                phone: '+923005550103',
                isOnline: false,
                lastSeen: DateTime(2026, 11, 29, 8, 5),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Last location: 08:05'), findsOneWidget);
      expect(find.textContaining('2026-11-29'), findsNothing);
    });
  });
}
