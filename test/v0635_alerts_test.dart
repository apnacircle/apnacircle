import 'package:apnacircle/core/alerts.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/l10n/strings.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/screens/alerts_screen.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/notification_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.6.35 part 3 — members control their own alerts.
///
/// * A member toggles their OWN alerts with no parent PIN, and
///   the change sticks (persisted locally, published when synced).
/// * A parent CANNOT switch a member's alerts off (or on) for
///   them — the write path refuses it.
/// * A child's alerts stay parent-controlled (PIN gate in the UI,
///   write path still accepts the change once the PIN is given).
void main() {
  SharedPreferences.setMockInitialValues({});

  Member member(String id, String role) => Member(
        id: id,
        name: id,
        phone: '+92300$id',
        role: role,
      );

  group('member toggles their own alerts (service level)', () {
    test('a member can turn their own alert off, and it sticks', () async {
      final family = FamilyService();
      family.addMember(member('member1', 'member'));
      // Default is ON for lowBattery; the member turns it off.
      family.setAlert('member1', AlertType.lowBattery, false);
      expect(
        family.members.first.alerts[AlertType.lowBattery],
        isFalse,
      );
      // And back on again.
      family.setAlert('member1', AlertType.lowBattery, true);
      expect(
        family.members.first.alerts[AlertType.lowBattery],
        isTrue,
      );
      // Persisted: a fresh service loading from storage sees it.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final reloaded = FamilyService();
      await reloaded.load();
      expect(
        reloaded.members
            .firstWhere((m) => m.id == 'member1')
            .alerts[AlertType.lowBattery],
        isTrue,
      );
    });
  });

  group('parent cannot toggle a member\'s alerts (write path)', () {
    test('setAlert for another member\'s id is refused, alerts unchanged',
        () {
      final family = FamilyService();
      // The local user is the parent (first member in demo mode).
      family.addMember(member('parent', 'parent'));
      family.addMember(member('member1', 'member'));
      // The parent tries to switch the member's SOS off.
      family.setAlert('member1', AlertType.sos, false);
      // Refused: nothing stored, defaults still apply.
      expect(
        family.members
            .firstWhere((m) => m.id == 'member1')
            .alerts[AlertType.sos],
        isNull,
      );
      // The parent's own alerts are untouched too.
      expect(
        family.members
            .firstWhere((m) => m.id == 'parent')
            .alerts[AlertType.sos],
        isNull,
      );
    });

    test('a member cannot toggle ANOTHER member\'s alerts either', () {
      final family = FamilyService();
      family.addMember(member('member1', 'member'));
      family.addMember(member('member2', 'member'));
      family.setAlert('member2', AlertType.sos, false);
      expect(
        family.members
            .firstWhere((m) => m.id == 'member2')
            .alerts[AlertType.sos],
        isNull,
      );
      // Their own alerts still work.
      family.setAlert('member1', AlertType.sos, false);
      expect(
        family.members
            .firstWhere((m) => m.id == 'member1')
            .alerts[AlertType.sos],
        isFalse,
      );
    });
  });

  group('child behaviour unchanged', () {
    test('setAlert still applies for a child target (parent-controlled)',
        () {
      final family = FamilyService();
      family.addMember(member('parent', 'parent'));
      family.addMember(member('child1', 'child'));
      // The service accepts the change — the PIN gate lives in
      // the UI (AlertsScreen), exactly as before.
      family.setAlert('child1', AlertType.lowBattery, false);
      expect(
        family.members
            .firstWhere((m) => m.id == 'child1')
            .alerts[AlertType.lowBattery],
        isFalse,
      );
    });
  });

  group('AlertsScreen — PIN gate follows the role', () {
    Future<void> pumpAlerts(
      WidgetTester tester,
      FamilyService family,
    ) async {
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
    }

    testWidgets('member: tapping a switch flips it, no PIN dialog',
        (tester) async {
      final family = FamilyService();
      family.addMember(member('me', 'member'));
      await pumpAlerts(tester, family);
      // The member sees their own intro, not the PIN rule.
      expect(find.text(tr(false, 'alert_member_intro')), findsOneWidget);
      final tile = find.widgetWithText(SwitchListTile, 'Low battery');
      await tester.scrollUntilVisible(tile, 500);
      await tester.tap(
        find.descendant(of: tile, matching: find.byType(Switch)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        family.members.first.alerts[AlertType.lowBattery],
        isFalse,
      );
    });

    testWidgets('child: tapping a switch asks for the parent PIN',
        (tester) async {
      final family = FamilyService();
      family.addMember(member('me', 'child'));
      await pumpAlerts(tester, family);
      expect(find.text(tr(false, 'scr_alertsIntro')), findsOneWidget);
      final tile = find.widgetWithText(SwitchListTile, 'Low battery');
      await tester.scrollUntilVisible(tile, 500);
      await tester.tap(
        find.descendant(of: tile, matching: find.byType(Switch)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      // Nothing changed until the PIN is entered.
      expect(
        family.members.first.alerts[AlertType.lowBattery],
        isNull,
      );
    });
  });
}
