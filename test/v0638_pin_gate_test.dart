import 'dart:async';

import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/core/office_hours.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/screens/circle_screen.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/firebase_bootstrap.dart';
import 'package:apnacircle/services/office_hours_service.dart';
import 'package:apnacircle/services/onboarding_service.dart';
import 'package:apnacircle/services/pin_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/widgets/office_hours_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.6.38 — PIN gate on setting/changing the office hours.
///
/// The head sets the hours in three places (create an office
/// circle, edit from the Circle screen, edit from the Map
/// banner) and EVERY one must ask for the parent PIN first — the
/// same SHA-256 `apnacircle:<pin>` the app locks already use
/// (PinService.hashPin / resolveParentPinHash), via the same
/// PinGateDialog. Correct PIN → the hours apply (and the
/// consent version-bump still happens exactly as in v0.6.37).
/// Wrong PIN → refused with a clear error, hours unchanged.
/// Cancel → nothing changes. The RTDB writes are replaced by
/// test doubles that record the calls (Firebase is unavailable
/// in tests).
void main() {
  OfficeHoursConfig dayHours({int version = 1000}) =>
      const OfficeHoursConfig(
        startMinutes: 9 * 60,
        endMinutes: 17 * 60,
        days: {1, 2, 3, 4, 5},
        version: 1000,
      );

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('PIN gate on office hours', () {
    late StreamController<Map<String, dynamic>?> officeStream;
    late FakeSync sync;
    late FakeFamily family;
    late TestOfficeHoursService office;
    late PinService pin;

    setUp(() async {
      officeStream = StreamController<Map<String, dynamic>?>.broadcast();
      sync = FakeSync();
      family = FakeFamily();
      family.mine = const Member(
        id: 'head',
        name: 'Head',
        phone: '03001234567',
        role: 'parent',
      );
      office = TestOfficeHoursService(
        sync: sync,
        family: family,
        officeStream: (_) => officeStream.stream,
        createTimer: (_, __) => Timer(const Duration(days: 1), () {}),
      );
      pin = PinService();
      await pin.setPin('1234');
    });

    tearDown(() async {
      office.dispose();
      await officeStream.close();
    });

    Future<void> pumpBanner(WidgetTester tester) async {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: LanguageService()),
            ChangeNotifierProvider<SyncService>.value(value: sync),
            ChangeNotifierProvider<FamilyService>.value(value: family),
            ChangeNotifierProvider<OfficeHoursService>.value(value: office),
            ChangeNotifierProvider<PinService>.value(value: pin),
          ],
          child: const MaterialApp(
            home: Scaffold(body: OfficeHoursBanner()),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    Future<void> pumpCircleScreen(WidgetTester tester) async {
      // CircleScreen shows an offline placeholder unless the app
      // is live (FirebaseBootstrap.available + signed in) — flip
      // the flag AFTER building every fake (AuthService's ctor
      // touches FirebaseAuth only when the flag is true).
      final auth = FakeAuth();
      FirebaseBootstrap.available = true;
      addTearDown(() => FirebaseBootstrap.available = false);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AuthService>.value(
              value: auth,
            ),
            ChangeNotifierProvider<SyncService>.value(value: sync),
            ChangeNotifierProvider<FamilyService>.value(value: family),
            ChangeNotifierProvider<OfficeHoursService>.value(value: office),
            ChangeNotifierProvider<PinService>.value(value: pin),
            ChangeNotifierProvider<OnboardingService>.value(
              value: OnboardingService(),
            ),
            ChangeNotifierProvider<LanguageService>.value(
              value: LanguageService(),
            ),
          ],
          child: const MaterialApp(home: CircleScreen()),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    /// Tap the PIN prompt's Unlock after typing [entered].
    /// (After enterText ALWAYS pump before tapping — the dialog
    /// rebuilds on the controller and the button may not be in
    /// the tree yet. The prompt's field is the LAST TextField:
    /// the dialog lives in the Overlay, after the page's own
    /// fields — `.first` would type into the circle-name field.)
    Future<void> enterPinAndUnlock(
      WidgetTester tester,
      String entered,
    ) async {
      await tester.enterText(find.byType(TextField).last, entered);
      await tester.pump();
      await tester.tap(find.text('Unlock'));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('banner edit, correct PIN: editor opens and hours apply',
        (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpBanner(tester);
      expect(find.text('Edit hours'), findsOneWidget);

      await tester.tap(find.text('Edit hours'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Parent PIN — office hours'), findsOneWidget);

      await enterPinAndUnlock(tester, '1234');
      expect(find.text('Working days'), findsOneWidget);

      // Save keeps the shown 9:00–17:00, Mon–Fri (v0.6.38: the
      // 'save' key is now translated, so the button reads 'Save').
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump();
      expect(office.proposed, hasLength(1));
      expect(office.proposed.single.start, 9 * 60);
      expect(office.proposed.single.end, 17 * 60);
      expect(office.proposed.single.days, {1, 2, 3, 4, 5});
    });

    testWidgets('banner edit, wrong PIN: refused, error shown, hours '
        'unchanged', (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpBanner(tester);

      await tester.tap(find.text('Edit hours'));
      await tester.pump();
      await tester.pump();

      await enterPinAndUnlock(tester, '9999');
      expect(
        find.text('Wrong PIN — office hours were not changed.'),
        findsOneWidget,
      );
      // The editor never opened and nothing was proposed.
      expect(find.text('Working days'), findsNothing);
      expect(office.proposed, isEmpty);

      // Cancelling the prompt after the refusal changes nothing.
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.text('Parent PIN — office hours'), findsNothing);
      expect(office.proposed, isEmpty);
    });

    testWidgets('banner edit, cancelled prompt: nothing changes',
        (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpBanner(tester);

      await tester.tap(find.text('Edit hours'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Parent PIN — office hours'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.text('Working days'), findsNothing);
      expect(office.proposed, isEmpty);
    });

    testWidgets('circle create, correct PIN: office circle is created '
        'with the picked hours', (tester) async {
      await pumpCircleScreen(tester);

      await tester.enterText(find.byType(TextField).first, 'My Office');
      await tester.pump();
      await tester.ensureVisible(find.byType(SwitchListTile));
      await tester.pump();
      await tester.tap(find.byType(SwitchListTile));
      await tester.pump();
      await tester.ensureVisible(
        find.text('Create circle & get invite code'),
      );
      await tester.pump();
      await tester.tap(find.text('Create circle & get invite code'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Parent PIN — office hours'), findsOneWidget);

      await enterPinAndUnlock(tester, '1234');
      expect(sync.createdName, 'My Office');
      expect(sync.createdOffice, isNotNull);
      expect(sync.createdOffice!.startMinutes, 9 * 60);
      expect(sync.createdOffice!.endMinutes, 17 * 60);
      expect(sync.createdOffice!.days, {1, 2, 3, 4, 5});
    });

    testWidgets('circle create, wrong PIN: refused, no circle created',
        (tester) async {
      await pumpCircleScreen(tester);

      await tester.enterText(find.byType(TextField).first, 'My Office');
      await tester.pump();
      await tester.ensureVisible(find.byType(SwitchListTile));
      await tester.pump();
      await tester.tap(find.byType(SwitchListTile));
      await tester.pump();
      await tester.ensureVisible(
        find.text('Create circle & get invite code'),
      );
      await tester.pump();
      await tester.tap(find.text('Create circle & get invite code'));
      await tester.pump();
      await tester.pump();

      await enterPinAndUnlock(tester, '9999');
      expect(
        find.text('Wrong PIN — office hours were not changed.'),
        findsOneWidget,
      );
      expect(sync.createdOffice, isNull);
      expect(sync.createdName, isNull);
    });

    testWidgets('circle edit, correct PIN: editor opens and hours apply',
        (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpCircleScreen(tester);
      expect(find.text('Office hours'), findsWidgets);

      await tester.ensureVisible(find.text('Edit hours'));
      await tester.pump();
      await tester.tap(find.text('Edit hours'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Parent PIN — office hours'), findsOneWidget);

      await enterPinAndUnlock(tester, '1234');
      expect(find.text('Working days'), findsOneWidget);

      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump();
      expect(office.proposed, hasLength(1));
      expect(office.proposed.single.start, 9 * 60);
      expect(office.proposed.single.end, 17 * 60);
    });

    testWidgets('circle edit, wrong PIN: refused, hours unchanged',
        (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpCircleScreen(tester);

      await tester.ensureVisible(find.text('Edit hours'));
      await tester.pump();
      await tester.tap(find.text('Edit hours'));
      await tester.pump();
      await tester.pump();

      await enterPinAndUnlock(tester, '9999');
      expect(
        find.text('Wrong PIN — office hours were not changed.'),
        findsOneWidget,
      );
      expect(find.text('Working days'), findsNothing);
      expect(office.proposed, isEmpty);
    });
  });
}

/// OfficeHoursService that records proposed hours instead of
/// writing to RTDB (unavailable in tests). The version bump /
/// consent-stale behaviour itself is unchanged from v0.6.37.
class TestOfficeHoursService extends OfficeHoursService {
  TestOfficeHoursService({
    required super.sync,
    required super.family,
    required super.officeStream,
    required super.createTimer,
  });

  final List<({int start, int end, Set<int> days})> proposed = [];

  @override
  Future<bool> proposeHours({
    required int startMinutes,
    required int endMinutes,
    required Set<int> days,
  }) async {
    proposed.add((start: startMinutes, end: endMinutes, days: days));
    notifyListeners();
    return true;
  }
}

class FakeAuth extends AuthService {
  @override
  bool get signedIn => true;

  @override
  String? get email => 'head@example.com';
}

/// SyncService with an overridable active circle (head role) and
/// a recorded createCircle call (no Firebase).
class FakeSync extends SyncService {
  FakeSync() : super(AuthService());

  String? createdName;
  OfficeHoursConfig? createdOffice;

  @override
  String? get activeCircleId => 'c-office';

  @override
  CircleInfo? get activeCircle => CircleInfo(
        id: 'c-office',
        name: 'Office',
        role: 'parent',
        inviteCode: '123456',
        createdAt: DateTime(2026, 11, 30),
      );

  @override
  List<CircleInfo> get myCircles => const [];

  @override
  Future<void> setActiveCircle(String circleId) async {}

  @override
  Future<void> refreshMyCircles() async {}

  @override
  Future<String?> fetchPinHash(String circleId) async => null;

  @override
  Future<(CircleInfo?, String?)> createCircle(
    String name, {
    String? pinHash,
    OfficeHoursConfig? office,
  }) async {
    createdName = name.trim().isEmpty ? 'Family' : name.trim();
    createdOffice = office;
    return (
      CircleInfo(
        id: 'c-new',
        name: createdName!,
        role: 'parent',
        inviteCode: '654321',
        createdAt: DateTime(2026, 11, 30),
      ),
      null,
    );
  }
}

/// FamilyService with settable members (no Firebase).
class FakeFamily extends FamilyService {
  Member? _mine;
  List<Member> all = [];

  set mine(Member? value) => _mine = value;

  @override
  Member? get myMember => _mine;

  @override
  List<Member> get members => List.unmodifiable(all);
}
