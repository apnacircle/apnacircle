import 'package:apnacircle/core/activation_code.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/screens/plan_screen.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/billing_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/pin_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/services/trial_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.6.39 — activation codes + tiered per-circle plans.
///
/// Pure rules (code format, tier caps, expiry math, redemption
/// guards, first-claim-wins) are tested without Firebase, and the
/// Plan screen flows (tiers + current plan, redeem, PIN-gated
/// code generation) run against a FakeSync that records the calls
/// (Firebase is unavailable in tests).
void main() {
  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
  });

  const nowMs = 1795000000000; // fixed "now" for expiry math.

  // Default expiry is 30 days from REAL now (not the fixed nowMs):
  // FamilyService.memberCap reads the real clock, so a fixed-date
  // expiry turned into a time bomb once the calendar passed it
  // (failed 1 Jan 2027). Still > nowMs, so the fixed-now checks
  // below keep passing.
  CirclePlan plan(String tier, {int? expiresAtMs}) => CirclePlan(
        tier: tier,
        expiresAtMs: expiresAtMs ??
            DateTime.now().millisecondsSinceEpoch + 30 * 24 * 60 * 60 * 1000,
        code: 'ABCDEFGHJKMN',
        redeemedBy: 'u1',
        redeemedAtMs: nowMs,
      );

  group('activation code format', () {
    test('generated codes are 12 unambiguous chars', () {
      for (var i = 0; i < 100; i++) {
        final code = newActivationCode();
        expect(code.length, activationCodeLength);
        expect(isValidActivationCodeFormat(code), isTrue);
        expect(code.contains('0'), isFalse);
        expect(code.contains('O'), isFalse);
        expect(code.contains('1'), isFalse);
        expect(code.contains('I'), isFalse);
        expect(code.contains('L'), isFalse);
      }
    });

    test('deterministic with an injected random source', () {
      var n = 0;
      final code = newActivationCode((max) => (n++) % max);
      expect(code, 'ABCDEFGHJKMN');
      expect(formatActivationCode(code), 'ABCD-EFGH-JKMN');
    });

    test('normalize strips dashes/spaces and upper-cases', () {
      expect(normalizeActivationCode('abcd-efgh-jkmn'), 'ABCDEFGHJKMN');
      expect(normalizeActivationCode(' abcd efgh jkmn '), 'ABCDEFGHJKMN');
    });

    test('validation rejects bad shapes', () {
      expect(isValidActivationCodeFormat('ABCD-EFGH-JKMN'), isTrue);
      expect(isValidActivationCodeFormat('ABCDEFGHJKM'), isFalse); // 11
      expect(isValidActivationCodeFormat('ABCDEFGHJKMNP'), isFalse); // 13
      expect(isValidActivationCodeFormat('ABCDEFGHJKLM'), isFalse); // L
      expect(isValidActivationCodeFormat('ABCDEFGHJKMO'), isFalse); // O
      expect(isValidActivationCodeFormat('ABCDEFGHJKLM'.replaceAll('L', '1')),
          isFalse); // 1
      expect(isValidActivationCodeFormat('ABCDEFGHJK0N'), isFalse); // 0
      expect(isValidActivationCodeFormat(''), isFalse);
    });
  });

  group('tiers and caps', () {
    test('tier -> cap mapping', () {
      expect(tierMemberCap('silver'), 10);
      expect(tierMemberCap('gold'), 20);
      expect(tierMemberCap('platinum'), 40);
      expect(tierMemberCap(null), 10);
      expect(tierMemberCap('bogus'), 10);
      expect(isValidTier('silver'), isTrue);
      expect(isValidTier('gold'), isTrue);
      expect(isValidTier('platinum'), isTrue);
      expect(isValidTier(null), isFalse);
      expect(isValidTier('family'), isFalse);
    });

    test('expiry is exactly 365 days after redemption', () {
      expect(planExpiryMs(1000), 1000 + 365 * 24 * 60 * 60 * 1000);
      expect(planExpiryMs(0), 31536000000);
    });

    test('effective cap falls back to 10 on expiry or no plan', () {
      expect(effectiveMemberCap(null), 10);
      expect(
        effectiveMemberCap(
          plan('gold', expiresAtMs: nowMs + 1000),
          now: DateTime.fromMillisecondsSinceEpoch(nowMs),
        ),
        20,
      );
      expect(
        effectiveMemberCap(
          plan('platinum', expiresAtMs: nowMs - 1000),
          now: DateTime.fromMillisecondsSinceEpoch(nowMs),
        ),
        10,
      );
      expect(
        effectiveMemberCap(
          plan('platinum', expiresAtMs: nowMs),
          now: DateTime.fromMillisecondsSinceEpoch(nowMs),
        ),
        10,
      );
      expect(
        effectiveMemberCap(
          plan('platinum'),
          now: DateTime.fromMillisecondsSinceEpoch(nowMs),
        ),
        40,
      );
    });
  });

  group('redemption guards', () {
    test('each failure maps to its error key, success is null', () {
      expect(
        redemptionGuard(
          hasCircle: false,
          isAdmin: true,
          codeExists: true,
          codeUsed: false,
        ),
        'code_noCircle',
      );
      expect(
        redemptionGuard(
          hasCircle: true,
          isAdmin: false,
          codeExists: true,
          codeUsed: false,
        ),
        'code_notAdmin',
      );
      expect(
        redemptionGuard(
          hasCircle: true,
          isAdmin: true,
          codeExists: false,
          codeUsed: false,
        ),
        'code_unknown',
      );
      expect(
        redemptionGuard(
          hasCircle: true,
          isAdmin: true,
          codeExists: true,
          codeUsed: true,
        ),
        'code_used',
      );
      expect(
        redemptionGuard(
          hasCircle: true,
          isAdmin: true,
          codeExists: true,
          codeUsed: false,
        ),
        isNull,
      );
    });
  });

  group('two-step redeem — pure guards', () {
    ActivationCodeRecord codeRecord({
      String plan = 'gold',
      String? usedBy,
      int? usedAtMs,
      String? circleId,
    }) =>
        ActivationCodeRecord(
          code: 'ABCDEFGHJKMN',
          plan: plan,
          createdBy: 'owner',
          createdAtMs: 1000,
          usedBy: usedBy,
          usedAtMs: usedAtMs,
          circleId: circleId,
        );

    CirclePlan planFor(String tier, int usedAtMs) => CirclePlan(
          tier: tier,
          expiresAtMs: planExpiryMs(usedAtMs),
          code: 'ABCDEFGHJKMN',
          redeemedBy: 'u1',
          redeemedAtMs: usedAtMs,
        );

    test('isRecoveryRedeem: only mine, for this circle', () {
      expect(
        isRecoveryRedeem(
          record: codeRecord(
            usedBy: 'u1',
            usedAtMs: 5000,
            circleId: 'c-1',
          ),
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isTrue,
      );
      // Consumed by me for a DIFFERENT circle: still "used".
      expect(
        isRecoveryRedeem(
          record: codeRecord(
            usedBy: 'u1',
            usedAtMs: 5000,
            circleId: 'c-9',
          ),
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      // Consumed by someone else for this circle: not mine.
      expect(
        isRecoveryRedeem(
          record: codeRecord(
            usedBy: 'u2',
            usedAtMs: 5000,
            circleId: 'c-1',
          ),
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      // Unused code: nothing to recover.
      expect(
        isRecoveryRedeem(
          record: codeRecord(),
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
    });

    // The RTDB rule on circles/{id}/info/plan is mirrored here
    // by isPlanWriteAllowedByCode — the server enforces the same
    // checks, and the rules themselves are verified in the
    // Firebase console (no local rules simulator exists).
    test('isPlanWriteAllowedByCode: the step-2 rule, mirrored', () {
      final committed = codeRecord(
        usedBy: 'u1',
        usedAtMs: 5000,
        circleId: 'c-1',
      );
      // Exact match: allowed.
      expect(
        isPlanWriteAllowedByCode(
          plan: planFor('gold', 5000),
          code: committed,
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isTrue,
      );
      // Direct plan write naming an UNUSED code: refused.
      expect(
        isPlanWriteAllowedByCode(
          plan: planFor('gold', 5000),
          code: codeRecord(),
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      // Code consumed by someone else: refused.
      expect(
        isPlanWriteAllowedByCode(
          plan: planFor('gold', 5000),
          code: codeRecord(
            usedBy: 'u2',
            usedAtMs: 5000,
            circleId: 'c-1',
          ),
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      // Code consumed by me for a DIFFERENT circle: refused.
      expect(
        isPlanWriteAllowedByCode(
          plan: planFor('gold', 5000),
          code: codeRecord(
            usedBy: 'u1',
            usedAtMs: 5000,
            circleId: 'c-9',
          ),
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      // Tier mismatch / wrong redeemer / wrong expiry: refused.
      expect(
        isPlanWriteAllowedByCode(
          plan: planFor('silver', 5000),
          code: committed,
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      expect(
        isPlanWriteAllowedByCode(
          plan: CirclePlan(
            tier: 'gold',
            expiresAtMs: planExpiryMs(5000),
            code: 'ABCDEFGHJKMN',
            redeemedBy: 'u2',
            redeemedAtMs: 5000,
          ),
          code: committed,
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      expect(
        isPlanWriteAllowedByCode(
          plan: CirclePlan(
            tier: 'gold',
            expiresAtMs: planExpiryMs(9999),
            code: 'ABCDEFGHJKMN',
            redeemedBy: 'u1',
            redeemedAtMs: 5000,
          ),
          code: committed,
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
      expect(
        isPlanWriteAllowedByCode(
          plan: planFor('gold', 9999),
          code: committed,
          myUid: 'u1',
          circleId: 'c-1',
        ),
        isFalse,
      );
    });
  });

  group('two-step redeem — flow (fake database)', () {
    late RedeemFakeSync sync;

    setUp(() {
      sync = RedeemFakeSync();
      sync.codes['ABCDEFGHJKMN'] = const ActivationCodeRecord(
        code: 'ABCDEFGHJKMN',
        plan: 'gold',
        createdBy: 'owner',
        createdAtMs: 1000,
      );
    });

    test('redeem success consumes the code, then writes the plan',
        () async {
      final (ok, err) = await sync.redeemActivationCode('ABCD-EFGH-JKMN');
      expect(err, isNull);
      expect(ok, isTrue);
      expect(sync.step1Writes, 1);
      expect(sync.step2Writes, 1);
      final code = sync.codes['ABCDEFGHJKMN']!;
      expect(code.usedBy, 'u1');
      expect(code.circleId, 'c-1');
      expect(code.usedAtMs, isNotNull);
      final plan = sync.plans['c-1']!;
      expect(plan.tier, 'gold');
      expect(plan.code, 'ABCDEFGHJKMN');
      expect(plan.redeemedBy, 'u1');
      expect(plan.redeemedAtMs, code.usedAtMs);
      expect(plan.expiresAtMs, code.usedAtMs! + 31536000000);
      expect(sync.activeCircle?.plan?.tier, 'gold');
    });

    test('crash between the steps: re-redeem recovers, no double consume',
        () async {
      sync.failStep2Once = true;
      final (ok1, err1) = await sync.redeemActivationCode('ABCDEFGHJKMN');
      expect(ok1, isFalse);
      expect(err1, 'code_failed');
      // Step 1 landed; step 2 did not.
      expect(sync.codes['ABCDEFGHJKMN']!.isUsed, isTrue);
      expect(sync.plans.containsKey('c-1'), isFalse);
      // Re-redeem: recovery completes step 2, same success.
      final (ok2, err2) = await sync.redeemActivationCode('ABCDEFGHJKMN');
      expect(err2, isNull);
      expect(ok2, isTrue);
      expect(sync.step1Writes, 1); // never consumed twice
      expect(sync.plans['c-1']?.tier, 'gold');
    });

    test('already consumed by me for this circle: re-redeem completes it',
        () async {
      sync.codes['ABCDEFGHJKMN'] = const ActivationCodeRecord(
        code: 'ABCDEFGHJKMN',
        plan: 'gold',
        createdBy: 'owner',
        createdAtMs: 1000,
        usedBy: 'u1',
        usedAtMs: 5000,
        circleId: 'c-1',
      );
      final (ok, err) = await sync.redeemActivationCode('ABCDEFGHJKMN');
      expect(err, isNull);
      expect(ok, isTrue);
      expect(sync.step1Writes, 0);
      final plan = sync.plans['c-1']!;
      expect(plan.redeemedAtMs, 5000);
      expect(plan.expiresAtMs, 5000 + 31536000000);
    });

    test('double-redeem by another user is denied', () async {
      expect((await sync.redeemActivationCode('ABCDEFGHJKMN')).$1, isTrue);
      sync.testUid = 'u2';
      final (ok, err) = await sync.redeemActivationCode('ABCDEFGHJKMN');
      expect(ok, isFalse);
      expect(err, 'code_used');
      expect(sync.step1Writes, 1);
      expect(sync.plans['c-1']?.redeemedBy, 'u1');
    });

    test('code consumed for another circle stays used for me too',
        () async {
      sync.codes['ABCDEFGHJKMN'] = const ActivationCodeRecord(
        code: 'ABCDEFGHJKMN',
        plan: 'gold',
        createdBy: 'owner',
        createdAtMs: 1000,
        usedBy: 'u1',
        usedAtMs: 5000,
        circleId: 'c-9',
      );
      final (ok, err) = await sync.redeemActivationCode('ABCDEFGHJKMN');
      expect(ok, isFalse);
      expect(err, 'code_used');
      expect(sync.step1Writes, 0);
      expect(sync.plans.containsKey('c-1'), isFalse);
    });

    test('non-admin is denied before any write', () async {
      sync.testRole = 'member';
      final (ok, err) = await sync.redeemActivationCode('ABCDEFGHJKMN');
      expect(ok, isFalse);
      expect(err, 'code_notAdmin');
      expect(sync.codes['ABCDEFGHJKMN']!.isUsed, isFalse);
      expect(sync.step1Writes, 0);
    });

    test('tampered client: parent role, but not this circle creator',
        () async {
      sync.testUid = 'u2'; // role stays 'parent'; c-1 belongs to u1
      final (ok, err) = await sync.redeemActivationCode('ABCDEFGHJKMN');
      expect(ok, isFalse);
      expect(err, 'code_failed');
      expect(sync.codes['ABCDEFGHJKMN']!.isUsed, isFalse);
      expect(sync.plans.containsKey('c-1'), isFalse);
    });

    test('unknown code and bad shape fail without writes', () async {
      final (ok1, err1) = await sync.redeemActivationCode('ZZZZ-ZZZZ-ZZZZ');
      expect(ok1, isFalse);
      expect(err1, 'code_unknown');
      final (ok2, err2) = await sync.redeemActivationCode('ABC');
      expect(ok2, isFalse);
      expect(err2, 'code_badFormat');
      expect(sync.step1Writes, 0);
      expect(sync.step2Writes, 0);
    });
  });

  group('code-admin claim', () {
    test('first claim wins: only when nobody claimed yet', () {
      expect(canClaimCodeAdmin(adminsNodeExists: false), isTrue);
      expect(canClaimCodeAdmin(adminsNodeExists: true), isFalse);
    });
  });

  group('record round-trips', () {
    test('ActivationCodeRecord keeps used state through toMap', () {
      const record = ActivationCodeRecord(
        code: 'ABCDEFGHJKMN',
        plan: 'gold',
        createdBy: 'u1',
        createdAtMs: 1000,
        usedBy: 'u2',
        usedAtMs: 2000,
        circleId: 'c-1',
      );
      expect(record.isUsed, isTrue);
      final back = ActivationCodeRecord.tryFromMap(
        record.toMap(),
        code: 'ABCDEFGHJKMN',
      );
      expect(back?.plan, 'gold');
      expect(back?.usedBy, 'u2');
      expect(back?.circleId, 'c-1');
      const unused = ActivationCodeRecord(
        code: 'ABCDEFGHJKMN',
        plan: 'silver',
        createdBy: 'u1',
        createdAtMs: 1000,
      );
      expect(unused.isUsed, isFalse);
      expect(unused.toMap().containsKey('usedBy'), isFalse);
    });

    test('bad maps are "unknown", never a usable record or plan', () {
      expect(
        ActivationCodeRecord.tryFromMap(
          {'plan': 'diamond', 'createdBy': 'u1', 'createdAt': 1},
          code: 'X',
        ),
        isNull,
      );
      expect(
        ActivationCodeRecord.tryFromMap(
          {'plan': 'gold', 'createdBy': 'u1'},
          code: 'X',
        ),
        isNull,
      );
      expect(CirclePlan.tryFromMap({'tier': 'gold'}), isNull);
      expect(CirclePlan.tryFromMap('not-a-map'), isNull);
      expect(CirclePlan.tryFromMap(null), isNull);
      final p = CirclePlan.tryFromMap(plan('gold').toMap());
      expect(p?.tier, 'gold');
      expect(p?.memberCap, 20);
      expect(p?.isActiveAt(nowMs), isTrue);
      expect(p?.isActiveAt(nowMs + 400 * 24 * 60 * 60 * 1000), isFalse);
    });

    test('CircleInfo keeps its plan through toJson/fromJson', () {
      final circle = CircleInfo(
        id: 'c-1',
        name: 'Family',
        role: 'parent',
        inviteCode: '123456',
        createdAt: DateTime(2026, 11, 30),
        plan: plan('gold'),
      );
      final back = CircleInfo.fromJson(circle.toJson());
      expect(back.plan?.tier, 'gold');
      expect(back.plan?.memberCap, 20);
      const noPlan = CircleInfo(id: 'c-2', name: 'Family');
      expect(CircleInfo.fromJson(noPlan.toJson()).plan, isNull);
    });
  });

  group('FamilyService cap follows the active circle plan', () {
    late FakeSync sync;
    late FamilyService family;

    setUp(() {
      sync = FakeSync();
      family = FamilyService()..attachSync(sync);
    });

    Member member(int i) => Member(
          id: 'm$i',
          name: 'M$i',
          phone: '03000000$i',
          role: 'child',
        );

    test('no plan: full at 10', () {
      sync.plan = null;
      expect(family.memberCap, 10);
      for (var i = 0; i < 10; i++) {
        expect(family.addMember(member(i)), isTrue);
      }
      expect(family.isFull, isTrue);
      expect(family.addMember(member(10)), isFalse);
    });

    test('gold plan: full at 20, not at 10', () {
      sync.plan = plan('gold');
      expect(family.memberCap, 20);
      for (var i = 0; i < 10; i++) {
        expect(family.addMember(member(i)), isTrue);
      }
      expect(family.isFull, isFalse);
      for (var i = 10; i < 20; i++) {
        expect(family.addMember(member(i)), isTrue);
      }
      expect(family.isFull, isTrue);
      expect(family.addMember(member(20)), isFalse);
    });

    test('expired platinum plan: back to 10', () {
      sync.plan = plan(
        'platinum',
        expiresAtMs: DateTime.now().millisecondsSinceEpoch - 1000,
      );
      expect(family.memberCap, 10);
    });
  });

  group('PlanScreen', () {
    late FakeSync sync;
    late PinService pin;
    late TrialService trial;

    setUp(() async {
      sync = FakeSync();
      pin = PinService();
      await pin.setPin('1234');
      trial = TrialService(
        deviceIdHashProvider: () async => 'hash-widget-phone',
      );
    });

    Future<void> pumpPlan(WidgetTester tester) async {
      await trial.load();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => LanguageService()),
            ChangeNotifierProvider<TrialService>.value(value: trial),
            // Uninitialized, like trial_test.dart — the screen
            // must handle the loading store state gracefully.
            ChangeNotifierProvider(create: (_) => BillingService()),
            ChangeNotifierProvider<SyncService>.value(value: sync),
            ChangeNotifierProvider<PinService>.value(value: pin),
          ],
          child: const MaterialApp(
            home: Scaffold(body: PlanScreen()),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    /// Tap the PIN prompt's Unlock after typing [entered].
    /// (After enterText ALWAYS pump before tapping — the dialog
    /// rebuilds on the controller. The prompt's field is the LAST
    /// TextField: the dialog lives in the Overlay.)
    Future<void> enterPinAndUnlock(
      WidgetTester tester,
      String entered,
    ) async {
      await tester.enterText(find.byType(TextField).last, entered);
      await tester.pump();
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
    }

    testWidgets('shows tiers, no-plan state, redeem + generate for admin',
        (tester) async {
      sync.plan = null;
      await pumpPlan(tester);

      expect(find.text('Plans for circles'), findsOneWidget);
      expect(
        find.text('Silver — \$5/year · up to 10 members'),
        findsOneWidget,
      );
      expect(
        find.text('Gold — \$10/year · up to 20 members'),
        findsOneWidget,
      );
      expect(
        find.text('Platinum — \$20/year · up to 40 members'),
        findsOneWidget,
      );
      expect(
        find.text('No paid plan — free, up to 10 members.'),
        findsOneWidget,
      );
      // Admin-only sections are visible (the screen is a
      // SingleChildScrollView, so below-fold children are built).
      expect(find.text('Have a code?'), findsOneWidget);
      expect(find.text('Generate activation codes'), findsWidgets);
      // Play boundary: the wallet itself is never offered — only
      // the debit-card route through Google Play.
      expect(find.text('JazzCash debit card (Google Play)'), findsOneWidget);
      expect(find.text('Easypaisa'), findsNothing);
      // Trial card and Play Billing path are untouched.
      expect(find.text('Start 7-day free trial'), findsOneWidget);
      expect(find.text('Buy — \$5/year'), findsOneWidget);
    });

    testWidgets('active gold plan shows cap + expiry', (tester) async {
      final expires = DateTime.now().add(const Duration(days: 30));
      sync.plan = CirclePlan(
        tier: 'gold',
        expiresAtMs: expires.millisecondsSinceEpoch,
        code: 'ABCDEFGHJKMN',
        redeemedBy: 'u1',
        redeemedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      await pumpPlan(tester);

      expect(find.text('Up to 20 members'), findsOneWidget);
      expect(
        find.text('Expires on ${DateFormat.yMMMd().format(expires)}'),
        findsOneWidget,
      );
      expect(find.text('No paid plan — free, up to 10 members.'),
          findsNothing);
    });

    testWidgets('expired plan shows the expired state', (tester) async {
      sync.plan = CirclePlan(
        tier: 'platinum',
        expiresAtMs:
            DateTime.now().subtract(const Duration(days: 1)).millisecondsSinceEpoch,
        code: 'ABCDEFGHJKMN',
        redeemedBy: 'u1',
        redeemedAtMs:
            DateTime.now().subtract(const Duration(days: 366)).millisecondsSinceEpoch,
      );
      await pumpPlan(tester);

      expect(
        find.text('Expired — back to 10 members. Existing members stay.'),
        findsOneWidget,
      );
    });

    testWidgets('non-admin sees no redeem and no generate', (tester) async {
      sync.role = 'member';
      await pumpPlan(tester);

      expect(find.text('Plans for circles'), findsOneWidget);
      expect(find.text('Have a code?'), findsNothing);
      expect(find.text('Generate activation codes'), findsNothing);
    });

    testWidgets('redeem success activates the plan', (tester) async {
      sync.plan = null;
      sync.redeemTier = 'gold';
      await pumpPlan(tester);

      await tester.ensureVisible(find.byType(TextField).first);
      await tester.pump();
      await tester.enterText(
        find.byType(TextField).first,
        'ABCD-EFGH-JKMN',
      );
      await tester.pump();
      await tester.ensureVisible(find.text('Redeem'));
      await tester.pump();
      await tester.tap(find.text('Redeem'));
      await tester.pumpAndSettle();

      expect(sync.redeemedCode, 'ABCD-EFGH-JKMN');
      expect(
        find.text('Plan activated on this circle for 1 year.'),
        findsOneWidget,
      );
      expect(find.text('Up to 20 members'), findsOneWidget);
    });

    testWidgets('redeem unknown code shows the error dialog',
        (tester) async {
      sync.plan = null;
      sync.redeemResult = (false, 'code_unknown');
      await pumpPlan(tester);

      await tester.ensureVisible(find.byType(TextField).first);
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, 'ZZZZ-ZZZZ-ZZZZ');
      await tester.pump();
      await tester.ensureVisible(find.text('Redeem'));
      await tester.pump();
      await tester.tap(find.text('Redeem'));
      await tester.pumpAndSettle();

      expect(
        find.text('This code does not exist. Check it and try again.'),
        findsOneWidget,
      );
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
    });

    testWidgets('generate codes: PIN gate, then list + generate',
        (tester) async {
      sync.myCodes = [
        const ActivationCodeRecord(
          code: 'ABCDEFGHJKMN',
          plan: 'silver',
          createdBy: 'u1',
          createdAtMs: 1000,
        ),
        const ActivationCodeRecord(
          code: 'PQRSTUVWXYZ2',
          plan: 'gold',
          createdBy: 'u1',
          createdAtMs: 2000,
          usedBy: 'u2',
          usedAtMs: 3000,
          circleId: 'c-1',
        ),
      ];
      sync.generatedCode = 'WXYZ23456789';
      await pumpPlan(tester);

      // Closed state: scroll the card into view first (ListView
      // only builds what is on screen), then tap the button
      // (the title is the other hit — `.last` is the button).
      await tester.ensureVisible(
        find.widgetWithText(FilledButton, 'Generate activation codes'),
      );
      await tester.pump();
      await tester.tap(
        find.widgetWithText(FilledButton, 'Generate activation codes'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Parent PIN — activation codes'), findsOneWidget);

      await enterPinAndUnlock(tester, '1234');
      expect(sync.claimed, isTrue);
      expect(find.text('My codes'), findsOneWidget);
      expect(find.text('ABCD-EFGH-JKMN'), findsOneWidget);
      expect(find.text('Unused'), findsOneWidget);
      expect(find.text('PQRS-TUVW-XYZ2'), findsOneWidget);
      expect(find.text('Used on Family'), findsOneWidget);

      await tester.ensureVisible(find.text('Generate code'));
      await tester.pump();
      await tester.tap(find.text('Generate code'));
      await tester.pumpAndSettle();
      expect(sync.generatedTier, 'silver');
      expect(find.text('WXYZ-2345-6789'), findsWidgets);
      expect(
        find.text('Code generated — copy it and send it to the buyer.'),
        findsOneWidget,
      );
    });

    testWidgets('generate codes, wrong PIN: refused, stays closed',
        (tester) async {
      await pumpPlan(tester);

      await tester.ensureVisible(
        find.widgetWithText(FilledButton, 'Generate activation codes'),
      );
      await tester.pump();
      await tester.tap(
        find.widgetWithText(FilledButton, 'Generate activation codes'),
      );
      await tester.pumpAndSettle();

      await enterPinAndUnlock(tester, '9999');
      expect(
        find.text('Wrong PIN — codes were not opened.'),
        findsOneWidget,
      );
      expect(find.text('My codes'), findsNothing);
      expect(sync.claimed, isFalse);
    });
  });
}

/// SyncService with a settable active circle + recording code
/// methods (no Firebase).
class FakeSync extends SyncService {
  FakeSync() : super(AuthService());

  CirclePlan? plan;
  String role = 'parent';

  bool claimed = false;
  bool claimResult = true;
  String? generatedTier;
  String generatedCode = 'WXYZ23456789';
  List<ActivationCodeRecord> myCodes = [];
  String? redeemedCode;
  String redeemTier = 'silver';
  (bool, String?) redeemResult = (true, null);

  @override
  String? get activeCircleId => 'c-1';

  @override
  CircleInfo? get activeCircle => CircleInfo(
        id: 'c-1',
        name: 'Family',
        role: role,
        inviteCode: '123456',
        createdAt: DateTime(2026, 11, 30),
        plan: plan,
      );

  @override
  List<CircleInfo> get myCircles =>
      activeCircle == null ? const [] : [activeCircle!];

  @override
  Future<void> setActiveCircle(String circleId) async {}

  @override
  Future<void> refreshMyCircles() async {}

  @override
  Future<String?> fetchPinHash(String circleId) async => null;

  @override
  Future<CirclePlan?> fetchCirclePlan(String circleId) async => plan;

  @override
  Future<int> fetchMemberCount(String circleId) async => 0;

  @override
  Future<bool> claimCodeAdmin() async {
    claimed = true;
    return claimResult;
  }

  @override
  Future<(String?, String?)> generateActivationCode(String tier) async {
    generatedTier = tier;
    return (generatedCode, null);
  }

  @override
  Future<List<ActivationCodeRecord>> fetchMyCodes() async =>
      List.of(myCodes);

  @override
  Future<(bool, String?)> redeemActivationCode(String rawCode) async {
    redeemedCode = rawCode;
    if (redeemResult.$1) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      plan = CirclePlan(
        tier: redeemTier,
        expiresAtMs: planExpiryMs(nowMs),
        code: normalizeActivationCode(rawCode),
        redeemedBy: 'u1',
        redeemedAtMs: nowMs,
      );
      notifyListeners();
    }
    return redeemResult;
  }
}

/// SyncService with the redeem path's database calls replaced by
/// an in-memory "committed" store that enforces the SAME checks
/// as the RTDB rules (v8 two-step redeem): step 1 only while the
/// code is unused and the circle is the writer's; step 2 only
/// when the committed code record allows the plan (see
/// [isPlanWriteAllowedByCode]). The REAL redeem flow code runs
/// (guards, recovery, step order) — only the Firebase transport
/// is faked. `failStep2Once` simulates a crash between the steps.
class RedeemFakeSync extends SyncService {
  RedeemFakeSync() : super(AuthService());

  final Map<String, ActivationCodeRecord> codes = {};
  final Map<String, CirclePlan> plans = {};
  final Map<String, String> circleCreators = {'c-1': 'u1'};

  String testUid = 'u1';
  String testRole = 'parent';
  bool failStep2Once = false;
  int step1Writes = 0;
  int step2Writes = 0;

  @override
  bool get isAvailable => true;

  @override
  String? get uid => testUid;

  @override
  String? get activeCircleId => 'c-1';

  @override
  CircleInfo? get activeCircle => CircleInfo(
        id: 'c-1',
        name: 'Family',
        role: testRole,
        inviteCode: '123456',
        createdAt: DateTime(2026, 11, 30),
        plan: plans['c-1'],
      );

  @override
  Future<ActivationCodeRecord?> readActivationCode(String code) async =>
      codes[code];

  @override
  Future<void> consumeActivationCode(
    String code,
    String circleId,
    int usedAtMs,
  ) async {
    step1Writes++;
    final record = codes[code];
    if (record == null) throw StateError('no such code');
    if (record.isUsed) throw StateError('already used');
    if (circleCreators[circleId] != testUid) {
      throw StateError('circle is not mine');
    }
    codes[code] = ActivationCodeRecord(
      code: code,
      plan: record.plan,
      createdBy: record.createdBy,
      createdAtMs: record.createdAtMs,
      usedBy: testUid,
      usedAtMs: usedAtMs,
      circleId: circleId,
    );
  }

  @override
  Future<void> writeCirclePlan(String circleId, CirclePlan plan) async {
    step2Writes++;
    if (failStep2Once) {
      failStep2Once = false;
      throw StateError('simulated crash between step 1 and step 2');
    }
    final record = codes[plan.code];
    if (record == null ||
        !isPlanWriteAllowedByCode(
          plan: plan,
          code: record,
          myUid: testUid,
          circleId: circleId,
        )) {
      throw StateError('plan write denied by code binding');
    }
    plans[circleId] = plan;
  }
}
