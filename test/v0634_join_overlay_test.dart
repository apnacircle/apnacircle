import 'package:apnacircle/core/join_request.dart';
import 'package:apnacircle/services/family_service.dart';
import 'office_hours_test_helper.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/main.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/join_request_service.dart';
import 'package:apnacircle/services/onboarding_service.dart';
import 'package:apnacircle/services/pin_service.dart';
import 'package:apnacircle/services/setup_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/widgets/join_request_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Fault #9 (v0.6.34) — a child's join request must surface
/// EVERYWHERE in the parent's app, not just on the Map tab.
///
/// Before: the only live watch lived in HomeMapScreen (active
/// circle only) and the only card with working Allow / Deny lived
/// on the Map tab; a request in a non-active circle was only a
/// plain-text line with no tap handler. The fix is a global
/// overlay in MaterialApp.builder (above the navigator) that
/// watches EVERY circle the phone parents and shows one prominent
/// Allow / Deny card on top of whatever screen is showing.
///
/// The live Firebase watch cannot run in a unit test (no Firebase
/// project here), so the widget tests use a fake service that
/// stands in for the live listener: it returns the seeded pending
/// list and records Allow / Deny. The real service's admin gating
/// (it only ever watches circles where this phone is admin) is
/// covered by the "no pending -> no card" test with the real
/// service, which watches nothing when there is nothing to watch.
void main() {
  group('pickJoinRequestToShow (pure)', () {
    JoinRequest req(String uid, {int atMs = 1000}) => JoinRequest(
          circleId: 'c1',
          uid: uid,
          name: 'Child $uid',
          phone: '03001234567',
          inviteCode: '482913',
          pinHashAttempt: 'x',
          requestedAtMs: atMs,
        );

    test('empty -> null', () {
      expect(pickJoinRequestToShow([], {}), isNull);
    });

    test('newest first, dismissed skipped', () {
      final newer = req('u2', atMs: 2000);
      final older = req('u1', atMs: 1000);
      expect(
        pickJoinRequestToShow([newer, older], {}),
        same(newer),
      );
      expect(
        pickJoinRequestToShow([newer, older], {'c1:u2'}),
        same(older),
      );
      expect(
        pickJoinRequestToShow([newer, older], {'c1:u2', 'c1:u1'}),
        isNull,
      );
    });

    test('key is circle + uid', () {
      expect(joinRequestKey(req('u9')), 'c1:u9');
    });
  });

  group('JoinRequestOverlay widget', () {
    JoinRequest makeReq({
      String uid = 'u1',
      String circleId = 'c1',
      String name = 'Ali',
      String phone = '03001234567',
      String pinHashAttempt = 'x',
      int? atMs,
    }) =>
        JoinRequest(
          circleId: circleId,
          uid: uid,
          name: name,
          phone: phone,
          inviteCode: '482913',
          pinHashAttempt: pinHashAttempt,
          requestedAtMs:
              atMs ?? DateTime.now().millisecondsSinceEpoch,
        );

    Future<void> pumpOverlay(
      WidgetTester tester, {
      required JoinRequestService joinRequests,
      PinService? pin,
    }) async {
      final lang = LanguageService();
      final sync = SyncService(AuthService());
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: lang),
            ChangeNotifierProvider.value(value: sync),
            ChangeNotifierProvider.value(value: pin ?? PinService()),
            ChangeNotifierProvider.value(value: joinRequests),
          ],
          child: MaterialApp(
            // Same wiring as GigBlowCircleApp in main.dart.
            builder: (context, child) => JoinRequestOverlay(
              child: child ?? const SizedBox.shrink(),
            ),
            home: const Scaffold(body: Text('behind')),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    testWidgets('no pending request -> no card, screen behind visible',
        (tester) async {
      // Real service: nothing watched (no Firebase in tests), so
      // nothing pending — the non-admin / no-request case.
      final real = JoinRequestService(
        sync: SyncService(AuthService()),
        auth: AuthService(),
      );
      await pumpOverlay(tester, joinRequests: real);
      expect(find.text('behind'), findsOneWidget);
      expect(find.text('Allow'), findsNothing);
      expect(find.text('Deny'), findsNothing);
      expect(
        find.text('1 child wants to join the circle'),
        findsNothing,
      );
    });

    testWidgets('pending request -> card on top, Allow calls service',
        (tester) async {
      final fake = _FakeJoinRequests();
      fake.setSeeded([makeReq()]);
      await pumpOverlay(tester, joinRequests: fake);
      expect(find.text('behind'), findsOneWidget);
      expect(
        find.text('1 child wants to join the circle'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Ali (03001234567)'),
        findsOneWidget,
      );
      expect(find.text('Allow'), findsOneWidget);
      expect(find.text('Deny'), findsOneWidget);

      await tester.tap(find.text('Allow'));
      await tester.pump();
      await tester.pump();
      expect(fake.approved, ['c1:u1']);
      expect(fake.denied, isEmpty);
      // Decided -> the card is gone (live listener drops it).
      expect(
        find.text('1 child wants to join the circle'),
        findsNothing,
      );
      expect(
        find.text('Ali has been allowed — they can now join the circle.'),
        findsOneWidget,
      );
    });

    testWidgets('Deny calls service and the card goes away',
        (tester) async {
      final fake = _FakeJoinRequests();
      fake.setSeeded([makeReq()]);
      await pumpOverlay(tester, joinRequests: fake);
      await tester.tap(find.text('Deny'));
      await tester.pump();
      await tester.pump();
      expect(fake.denied, ['c1:u1']);
      expect(fake.approved, isEmpty);
      expect(
        find.text('1 child wants to join the circle'),
        findsNothing,
      );
      expect(find.text('Ali has been denied.'), findsOneWidget);
    });

    testWidgets('dismiss once -> gone; same request re-fired -> still '
        'gone; NEW request -> card shows again', (tester) async {
      final fake = _FakeJoinRequests();
      final first = makeReq(name: 'Ali');
      final second = makeReq(
        uid: 'u2',
        name: 'Mehvish',
        phone: '03001112222',
      );
      fake.setSeeded([first]);
      await pumpOverlay(tester, joinRequests: fake);
      expect(find.textContaining('Ali (03001234567)'), findsOneWidget);

      // X dismisses this request once.
      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      expect(
        find.text('1 child wants to join the circle'),
        findsNothing,
      );
      // The same request arriving again (listener re-fire) must
      // NOT pop the card back up.
      fake.setSeeded([first]);
      await tester.pump();
      expect(
        find.text('1 child wants to join the circle'),
        findsNothing,
      );
      // A NEW request arrives -> the card shows again, for the
      // new child (newest first).
      fake.setSeeded([second, first]);
      await tester.pump();
      expect(
        find.text('2 children want to join the circle'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Mehvish (03001112222)'),
        findsOneWidget,
      );
    });

    testWidgets('newest pending request is shown first', (tester) async {
      final fake = _FakeJoinRequests();
      final older = makeReq(
        uid: 'u1',
        name: 'Ali',
        atMs: DateTime.now().millisecondsSinceEpoch - 60000,
      );
      final newer = makeReq(uid: 'u2', name: 'Mehvish');
      fake.setSeeded([newer, older]);
      await pumpOverlay(tester, joinRequests: fake);
      expect(
        find.text('2 children want to join the circle'),
        findsOneWidget,
      );
      expect(find.textContaining('Mehvish'), findsOneWidget);
      expect(find.textContaining('Ali'), findsNothing);
    });

    testWidgets('PIN match line: correct / wrong / unverifiable',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final pin = PinService();
      await pin.load();
      await pin.setPin('1234');
      final fake = _FakeJoinRequests();
      // Correct PIN typed by the child.
      fake.setSeeded([
        makeReq(pinHashAttempt: PinService.hashPin('1234')),
      ]);
      await pumpOverlay(tester, joinRequests: fake, pin: pin);
      expect(find.text('Parent PIN ✓ is correct.'), findsOneWidget);

      // Wrong PIN typed by the child.
      fake.setSeeded([
        makeReq(pinHashAttempt: PinService.hashPin('9999')),
      ]);
      await tester.pump();
      expect(
        find.text(
          'Parent PIN ✗ is wrong — this child entered the wrong code.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('no PIN on this phone -> unverifiable line, Allow still '
        'works', (tester) async {
      final fake = _FakeJoinRequests();
      fake.setSeeded([makeReq()]);
      await pumpOverlay(tester, joinRequests: fake);
      expect(
        find.textContaining('Parent PIN could not be verified'),
        findsOneWidget,
      );
      await tester.tap(find.text('Allow'));
      await tester.pump();
      await tester.pump();
      expect(fake.approved, ['c1:u1']);
    });

    testWidgets('wrong-PIN Allow asks first, inline — Cancel backs out, '
        '"Allow anyway" allows', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final pin = PinService();
      await pin.load();
      await pin.setPin('1234');
      final fake = _FakeJoinRequests();
      fake.setSeeded([
        makeReq(pinHashAttempt: PinService.hashPin('9999')),
      ]);
      await pumpOverlay(tester, joinRequests: fake, pin: pin);

      await tester.tap(find.text('Allow'));
      await tester.pump();
      expect(fake.approved, isEmpty);
      expect(
        find.text('Wrong parent code — allow anyway?'),
        findsOneWidget,
      );
      expect(find.text('Allow anyway'), findsOneWidget);

      // Cancel -> back to Allow / Deny, nothing decided.
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.text('Wrong parent code — allow anyway?'), findsNothing);
      expect(find.text('Allow'), findsOneWidget);
      expect(fake.approved, isEmpty);

      // Allow -> confirm -> Allow anyway -> approved.
      await tester.tap(find.text('Allow'));
      await tester.pump();
      await tester.tap(find.text('Allow anyway'));
      await tester.pump();
      await tester.pump();
      expect(fake.approved, ['c1:u1']);
    });
  });

  group('GigBlowCircleApp wiring', () {
    testWidgets('the overlay sits above AppRoot', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final lang = LanguageService();
      await lang.load();
      final onboarding = OnboardingService();
      await onboarding.load();
      final pin = PinService();
      await pin.load();
      final setup = SetupService();
      await setup.load();
      final auth = AuthService();
      final sync = SyncService(auth);
      final family = FamilyService()..attachSync(sync);
      final joinRequests = JoinRequestService(sync: sync, auth: auth);
      await joinRequests.load();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: lang),
            ChangeNotifierProvider.value(value: onboarding),
            ChangeNotifierProvider.value(value: joinRequests),
            ChangeNotifierProvider.value(value: pin),
            ChangeNotifierProvider.value(value: auth),
            ChangeNotifierProvider.value(value: sync),
            ChangeNotifierProvider.value(value: family),
            // v0.6.37: GigBlowCircleApp watches OfficeHoursService
            // (the app always provides it).
            ChangeNotifierProvider.value(
              value: testOfficeHours(sync: sync, family: family),
            ),
            ChangeNotifierProvider.value(value: setup),
          ],
          child: const GigBlowCircleApp(),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(JoinRequestOverlay), findsOneWidget);
      // No circles / no requests -> no card, first screen shows.
      expect(find.text('Allow'), findsNothing);
      expect(find.text('Choose your language'), findsOneWidget);
    });
  });
}

/// Stands in for the live Firebase listener: returns the seeded
/// pending list and records decisions. Allow / Deny remove the
/// request from the list (as the live listener would once the
/// server node changes) and notify, so the card disappears.
class _FakeJoinRequests extends JoinRequestService {
  _FakeJoinRequests()
      : super(sync: SyncService(AuthService()), auth: AuthService());

  List<JoinRequest> _seeded = [];
  final List<String> approved = [];
  final List<String> denied = [];

  /// Roles the parent chose on Allow (v0.6.35), as
  /// 'circle:uid:role' — parallel to [approved].
  final List<String> approvedRoles = [];

  void setSeeded(List<JoinRequest> reqs) {
    _seeded = List.of(reqs);
    notifyListeners();
  }

  @override
  List<JoinRequest> get allPendingRequests => List.unmodifiable(_seeded);

  @override
  void watchAdminCircles(
    List<CircleInfo> adminCircles, {
    String? pinHash,
  }) {
    // No-op in tests: the seeded list IS the watched data.
  }

  @override
  Future<bool> approve(
    String circleId,
    String uid, {
    String role = 'child',
  }) async {
    approved.add('$circleId:$uid');
    approvedRoles.add('$circleId:$uid:$role');
    _seeded.removeWhere((r) => r.circleId == circleId && r.uid == uid);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> deny(
    String circleId,
    String uid, {
    String reason = JoinDenyReason.parentDenied,
  }) async {
    denied.add('$circleId:$uid');
    _seeded.removeWhere((r) => r.circleId == circleId && r.uid == uid);
    notifyListeners();
    return true;
  }
}
