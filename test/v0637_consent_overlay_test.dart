import 'dart:async';

import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/core/office_hours.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/office_hours_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/widgets/office_consent_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

/// v0.6.37 — the global office-consent overlay.
///
/// The card must surface wherever the worker is in the app the
/// moment the head sets or changes the hours, show the exact
/// hours, and record Accept / Decline. The live RTDB write is
/// replaced here by a test subclass that records the decision
/// and flips the status (the real write returns false in tests
/// because Firebase is unavailable).
void main() {
  OfficeHoursConfig dayHours({int version = 1000}) => OfficeHoursConfig(
        startMinutes: 9 * 60,
        endMinutes: 17 * 60,
        days: {1, 2, 3, 4, 5},
        version: version,
      );

  Future<void> pumpOverlay(
    WidgetTester tester, {
    required TestOfficeHoursService office,
    required FakeSync sync,
  }) async {
    final lang = LanguageService();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: lang),
          ChangeNotifierProvider<SyncService>.value(value: sync),
          ChangeNotifierProvider<OfficeHoursService>.value(value: office),
        ],
        child: MaterialApp(
          builder: (context, child) => OfficeConsentOverlay(
            child: child ?? const SizedBox.shrink(),
          ),
          home: const Scaffold(body: Text('behind')),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  group('OfficeConsentOverlay', () {
    late StreamController<Map<String, dynamic>?> officeStream;
    late FakeSync sync;
    late FakeFamily family;
    late TestOfficeHoursService office;

    setUp(() {
      officeStream = StreamController<Map<String, dynamic>?>.broadcast();
      sync = FakeSync();
      family = FakeFamily();
      office = TestOfficeHoursService(
        sync: sync,
        family: family,
        officeStream: (_) => officeStream.stream,
        createTimer: (_, __) => Timer(const Duration(days: 1), () {}),
      );
    });

    tearDown(() async {
      office.dispose();
      await officeStream.close();
    });

    testWidgets('shows the card with the exact hours when consent is pending',
        (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpOverlay(tester, office: office, sync: sync);
      expect(find.text('Office hours — your agreement'), findsOneWidget);
      expect(find.text('Office'), findsOneWidget);
      expect(find.text('09:00–17:00, Mon–Fri'), findsOneWidget);
      expect(find.text('Accept'), findsOneWidget);
      expect(find.text('Decline'), findsOneWidget);
    });

    testWidgets('Accept records the decision and hides the card', (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpOverlay(tester, office: office, sync: sync);
      await tester.tap(find.text('Accept'));
      await tester.pump();
      await tester.pump();
      expect(office.lastDecision, 'accepted');
      expect(
        find.text('Office hours — your agreement'),
        findsNothing,
      );
    });

    testWidgets('Decline records the decision and hides the card', (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpOverlay(tester, office: office, sync: sync);
      await tester.tap(find.text('Decline'));
      await tester.pump();
      await tester.pump();
      expect(office.lastDecision, 'declined');
      expect(
        find.text('Office hours — your agreement'),
        findsNothing,
      );
    });

    testWidgets('no card for the head (they set the hours)', (tester) async {
      sync.role = 'parent';
      officeStream.add(dayHours().toMap());
      await pumpOverlay(tester, office: office, sync: sync);
      expect(
        find.text('Office hours — your agreement'),
        findsNothing,
      );
    });

    testWidgets('no card when there are no office hours (family circle)',
        (tester) async {
      await pumpOverlay(tester, office: office, sync: sync);
      expect(
        find.text('Office hours — your agreement'),
        findsNothing,
      );
    });

    testWidgets('dismissing with X hides it until the hours change', (tester) async {
      officeStream.add(dayHours().toMap());
      await pumpOverlay(tester, office: office, sync: sync);
      expect(find.text('Office hours — your agreement'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      expect(
        find.text('Office hours — your agreement'),
        findsNothing,
      );
      // A NEW hours version (the head changed the hours) shows
      // the card again.
      officeStream.add(dayHours(version: 2000).toMap());
      await tester.pump();
      await tester.pump();
      expect(find.text('Office hours — your agreement'), findsOneWidget);
      expect(find.text('09:00–17:00, Mon–Fri'), findsOneWidget);
    });
  });
}

/// OfficeHoursService that records the worker's decision locally
/// instead of writing to RTDB (unavailable in tests).
class TestOfficeHoursService extends OfficeHoursService {
  TestOfficeHoursService({
    required super.sync,
    required super.family,
    required super.officeStream,
    required super.createTimer,
  });

  OfficeConsentStatus forcedStatus = OfficeConsentStatus.pending;
  String? lastDecision;

  @override
  OfficeConsentStatus get myConsentStatus => forcedStatus;

  @override
  Future<bool> respondConsent(String status) async {
    lastDecision = status;
    forcedStatus = status == 'accepted'
        ? OfficeConsentStatus.accepted
        : OfficeConsentStatus.declined;
    notifyListeners();
    return true;
  }
}

/// SyncService with an overridable active circle + role (no
/// Firebase — the constructor alone is safe in tests).
class FakeSync extends SyncService {
  FakeSync() : super(AuthService());

  String role = 'member';

  @override
  String? get activeCircleId => 'c-office';

  @override
  CircleInfo? get activeCircle => CircleInfo(
        id: 'c-office',
        name: 'Office',
        role: role,
        inviteCode: '123456',
        createdAt: DateTime(2026, 11, 30),
      );
}

/// FamilyService with settable members (no Firebase).
class FakeFamily extends FamilyService {
  Member? _mine;
  List<Member> all = [];

  // ignore: annotate_overrides — FamilyService has a `me` getter;
  // this is a settable test double for myMember, not that getter.
  set mine(Member? value) => _mine = value;

  @override
  Member? get myMember => _mine;

  @override
  List<Member> get members => List.unmodifiable(all);
}
