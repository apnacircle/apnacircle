import 'package:apnacircle/core/location_service.dart';
import 'package:apnacircle/screens/home_map_screen.dart';
import 'package:apnacircle/screens/locks_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Fault #6 (v0.6.34) — cards too big.
///
/// (a) The "App Lock on this phone" card on the Locks screen was
/// a full multi-row Card (16pt title + note + full-width button +
/// "Every child's phone…" footer) even when the service was ON
/// and there was nothing to do. It is one compact row now.
/// (b) The map's location-sharing card showed the full
/// LocationStatusCard in every state except always+running, so
/// it started big and stayed big after "always" was granted.
/// The full card now shows ONLY when a fix is needed (off /
/// while-in-use); every other state is one compact line, and
/// "always" with the service not running yet is an amber line
/// with a refresh — never the big card again.
void main() {
  group('v0.6.34 (a) — App Lock service card state', () {
    test('null -> checking, true -> on, false -> off', () {
      expect(
        appLockServiceCardMode(null),
        AppLockServiceCardMode.checking,
      );
      expect(appLockServiceCardMode(true), AppLockServiceCardMode.on);
      expect(appLockServiceCardMode(false), AppLockServiceCardMode.off);
    });
  });

  group('v0.6.34 (a) — AppLockServiceCard widget', () {
    Future<void> pumpCard(
      WidgetTester tester,
      bool? serviceOn, {
      VoidCallback? onEnable,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppLockServiceCard(
              serviceOn: serviceOn,
              onRefresh: () {},
              onEnable: onEnable ?? () {},
            ),
          ),
        ),
      );
    }

    double cardHeight(WidgetTester tester) =>
        tester.getSize(find.byType(AppLockServiceCard)).height;

    testWidgets('ON is one tiny line: title only, no note, no footer',
        (tester) async {
      await pumpCard(tester, true);
      expect(find.text('App Lock is ON on this phone'), findsOneWidget);
      expect(
        find.text('Locked apps will be blocked on this phone.'),
        findsNothing,
      );
      expect(find.textContaining("Every child's phone"), findsNothing);
      expect(find.text('Enable App Lock'), findsNothing);
      // One row (~40px), not the old ~4-row card.
      expect(cardHeight(tester), lessThanOrEqualTo(48));
    });

    testWidgets('OFF is one compact row: warning + Enable, no long note',
        (tester) async {
      var enabled = false;
      await pumpCard(tester, false, onEnable: () => enabled = true);
      expect(find.text('App Lock is OFF on this phone'), findsOneWidget);
      expect(find.text('Enable App Lock'), findsOneWidget);
      expect(
        find.textContaining('Locked apps will NOT be blocked'),
        findsNothing,
      );
      expect(find.textContaining("Every child's phone"), findsNothing);
      await tester.tap(find.text('Enable App Lock'));
      expect(enabled, isTrue);
      expect(cardHeight(tester), lessThanOrEqualTo(48));
    });

    testWidgets('checking is one tiny line, no Enable button',
        (tester) async {
      await pumpCard(tester, null);
      expect(find.text('Checking App Lock service…'), findsOneWidget);
      expect(find.text('Enable App Lock'), findsNothing);
      expect(cardHeight(tester), lessThanOrEqualTo(48));
    });
  });

  group('v0.6.34 (b) — expanded location card only when a fix is needed',
      () {
    test('expanded only for whileInUse / off — never for null or always',
        () {
      expect(showExpandedLocationCard(state: null), isFalse);
      expect(
        showExpandedLocationCard(state: LocationSharingState.always),
        isFalse,
      );
      expect(
        showExpandedLocationCard(state: LocationSharingState.whileInUse),
        isTrue,
      );
      expect(
        showExpandedLocationCard(state: LocationSharingState.off),
        isTrue,
      );
    });

    test('compact line: on when always + running, amber when service lags',
        () {
      expect(
        locationCompactLine(
          state: LocationSharingState.always,
          serviceRunning: true,
        ),
        LocationCompactLine.sharingOn,
      );
      // "Always" granted but the service not running yet: still a
      // compact line (with refresh), NOT the big card — this is
      // the state that used to stay big until a restart/Refresh.
      expect(
        locationCompactLine(
          state: LocationSharingState.always,
          serviceRunning: false,
        ),
        LocationCompactLine.serviceNotRunning,
      );
      expect(
        locationCompactLine(state: null, serviceRunning: false),
        LocationCompactLine.checking,
      );
      expect(
        locationCompactLine(state: null, serviceRunning: true),
        LocationCompactLine.checking,
      );
    });

    test('green-line gate itself is unchanged (always + running)', () {
      expect(
        showCompactSharingCard(
          state: LocationSharingState.always,
          serviceRunning: false,
        ),
        isFalse,
      );
      expect(
        showCompactSharingCard(
          state: LocationSharingState.always,
          serviceRunning: true,
        ),
        isTrue,
      );
    });
  });
}
