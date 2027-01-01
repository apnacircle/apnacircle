// v0.6.43 tests — Play Billing route for the tiers + Play build
// flag. User order 6 Dec 2026: "dono tareeqe se code mukammal
// karein" — both payment routes complete.
//
// Play route: the three tiers are Google Play subscriptions
// (gigblow_circle_silver_yearly / gigblow_circle_gold_yearly /
// gigblow_circle_platinum_yearly). A confirmed purchase grants that
// tier to the active circle for 1 year (local record, same
// honesty as the family flag — no server receipt check yet),
// and the member cap on this phone moves to the tier's cap.
// Sideload route (v0.6.42) is unchanged: WhatsApp + bank + code.
//
// The store is faked (BillingService takes an InAppPurchase) so
// no real store is ever touched; the Plan screen is pumped with
// playBuildOverride true/false to test both builds without a
// rebuild.
import 'dart:async';

import 'package:apnacircle/core/activation_code.dart';
import 'package:apnacircle/core/constants.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/screens/plan_screen.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/billing_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/services/trial_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSync extends SyncService {
  _FakeSync(this.circle) : super(AuthService());

  final CircleInfo? circle;

  @override
  CircleInfo? get activeCircle => circle;

  @override
  String? get activeCircleId => circle?.id;
}

/// Fake Play store: serves the products it was given, records
/// buys, and lets the test push purchase-stream events (the
/// store confirming a purchase) by hand.
class _FakeStore implements InAppPurchase {
  _FakeStore({required this.productIds});

  final Set<String> productIds;
  final bought = <PurchaseParam>[];
  final completed = <PurchaseDetails>[];
  final purchaseEvents = StreamController<List<PurchaseDetails>>.broadcast();

  ProductDetails _details(String id) => ProductDetails(
        id: id,
        title: id,
        description: 'test product $id',
        price: '\$10.00',
        rawPrice: 10.0,
        currencyCode: 'USD',
      );

  PurchaseDetails purchase(String productId, PurchaseStatus status) =>
      PurchaseDetails(
        productID: productId,
        verificationData: PurchaseVerificationData(
          localVerificationData: '',
          serverVerificationData: '',
          source: 'test',
        ),
        transactionDate: DateTime.now().millisecondsSinceEpoch.toString(),
        status: status,
      );

  @override
  Future<bool> isAvailable() async => true;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream =>
      purchaseEvents.stream;

  @override
  Future<ProductDetailsResponse> queryProductDetails(
    Set<String> identifiers,
  ) async {
    final found = identifiers
        .where(productIds.contains)
        .map(_details)
        .toList();
    return ProductDetailsResponse(
      productDetails: found,
      notFoundIDs:
          identifiers.where((id) => !productIds.contains(id)).toList(),
    );
  }

  @override
  Future<bool> buyNonConsumable({
    required PurchaseParam purchaseParam,
  }) async {
    bought.add(purchaseParam);
    return true;
  }

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {}

  @override
  Future<bool> completePurchase(PurchaseDetails purchase) async {
    completed.add(purchase);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(
        invocation,
      );
}

void main() {
  group('v0.6.43 — tier product ids (pure)', () {
    test('tierProductId maps the three tiers, null otherwise', () {
      expect(tierProductId(tierSilver), 'gigblow_circle_silver_yearly');
      expect(tierProductId(tierGold), 'gigblow_circle_gold_yearly');
      expect(tierProductId(tierPlatinum), 'gigblow_circle_platinum_yearly');
      expect(tierProductId(null), isNull);
      expect(tierProductId('bogus'), isNull);
    });

    test('productIdTier is the inverse; family product is not a tier',
        () {
      expect(productIdTier('gigblow_circle_silver_yearly'), tierSilver);
      expect(productIdTier('gigblow_circle_gold_yearly'), tierGold);
      expect(productIdTier('gigblow_circle_platinum_yearly'), tierPlatinum);
      expect(productIdTier(AppConstants.billingProductId), isNull);
      expect(productIdTier('bogus'), isNull);
    });

    test('allBillingProductIds has the family + three tier ids', () {
      expect(allBillingProductIds, hasLength(4));
      expect(
        allBillingProductIds,
        containsAll([
          AppConstants.billingProductId,
          'gigblow_circle_silver_yearly',
          'gigblow_circle_gold_yearly',
          'gigblow_circle_platinum_yearly',
        ]),
      );
    });
  });

  group('v0.6.43 — BillingService tier purchases (fake store)', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
    });

    BillingService serviceWith(Set<String> productIds) =>
        BillingService(store: _FakeStore(productIds: productIds));

    test('initialize loads family + all three tier products', () async {
      final billing = serviceWith(allBillingProductIds);
      await billing.initialize();
      expect(billing.status, BillingStatus.ready);
      expect(billing.product?.id, AppConstants.billingProductId);
      expect(billing.tierProduct(tierSilver)?.id,
          'gigblow_circle_silver_yearly');
      expect(billing.tierProduct(tierGold)?.id, 'gigblow_circle_gold_yearly');
      expect(
        billing.tierProduct(tierPlatinum)?.id,
        'gigblow_circle_platinum_yearly',
      );
    });

    test('initialize with NO products at all reports productMissing',
        () async {
      final billing = serviceWith({});
      await billing.initialize();
      expect(billing.status, BillingStatus.productMissing);
    });

    test('initialize with only the family product is ready, '
        'tiers missing (partial availability)', () async {
      final billing = serviceWith({AppConstants.billingProductId});
      await billing.initialize();
      expect(billing.status, BillingStatus.ready);
      expect(billing.product?.id, AppConstants.billingProductId);
      expect(billing.tierProduct(tierGold), isNull);
    });

    test('buying Gold grants Gold to THAT circle for 1 year', () async {
      final store = _FakeStore(productIds: allBillingProductIds);
      final billing = BillingService(store: store);
      await billing.initialize();

      final started = await billing.buySubscription(
        productId: 'gigblow_circle_gold_yearly',
        circleId: 'c1',
      );
      expect(started, isTrue);
      expect(billing.status, BillingStatus.purchasePending);
      expect(billing.purchasedTier, isNull);

      // The store confirms the purchase on its stream.
      store.purchaseEvents.add(
        [store.purchase('gigblow_circle_gold_yearly', PurchaseStatus.purchased)],
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(billing.status, BillingStatus.purchased);
      expect(billing.purchasedTier, tierGold);
      expect(billing.purchasedTierCircleId, 'c1');
      expect(billing.playTierForCircle('c1'), tierGold);
      // A grant is per-circle: another circle gets nothing.
      expect(billing.playTierForCircle('c2'), isNull);
      expect(billing.playTierForCircle(null), isNull);
    });

    test('a Play grant expires 1 year after the purchase', () async {
      final store = _FakeStore(productIds: allBillingProductIds);
      final billing = BillingService(store: store);
      await billing.initialize();
      await billing.buySubscription(
        productId: 'gigblow_circle_silver_yearly',
        circleId: 'c1',
      );
      store.purchaseEvents.add(
        [store.purchase('gigblow_circle_silver_yearly', PurchaseStatus.purchased)],
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(billing.playTierForCircle('c1'), tierSilver);
      final boughtAt = billing.purchasedTierAtMs!;
      // 364 days on: still live. 366 days on: expired.
      expect(
        billing.playTierForCircle(
          'c1',
          nowMs: boughtAt + 364 * 24 * 60 * 60 * 1000,
        ),
        tierSilver,
      );
      expect(
        billing.playTierForCircle(
          'c1',
          nowMs: boughtAt + 366 * 24 * 60 * 60 * 1000,
        ),
        isNull,
      );
    });

    test('buySubscription with a missing tier product returns false',
        () async {
      final billing = serviceWith({AppConstants.billingProductId});
      await billing.initialize();
      final started = await billing.buySubscription(
        productId: 'gigblow_circle_gold_yearly',
        circleId: 'c1',
      );
      expect(started, isFalse);
      expect(billing.purchasedTier, isNull);
    });

    test('no-arg buySubscription still buys the family plan (v0.5)',
        () async {
      final store = _FakeStore(productIds: allBillingProductIds);
      final billing = BillingService(store: store);
      await billing.initialize();

      final started = await billing.buySubscription();
      expect(started, isTrue);
      store.purchaseEvents.add(
        [store.purchase(AppConstants.billingProductId, PurchaseStatus.purchased)],
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(billing.isSubscribed, isTrue);
      expect(billing.purchasedTier, isNull);
    });

    test('a pending tier purchase reports purchasePending, no grant',
        () async {
      final store = _FakeStore(productIds: allBillingProductIds);
      final billing = BillingService(store: store);
      await billing.initialize();
      store.purchaseEvents.add(
        [store.purchase('gigblow_circle_gold_yearly', PurchaseStatus.pending)],
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(billing.status, BillingStatus.purchasePending);
      expect(billing.purchasedTier, isNull);
    });

    test('grant survives a restart (persisted in prefs)', () async {
      final store = _FakeStore(productIds: allBillingProductIds);
      final billing = BillingService(store: store);
      await billing.initialize();
      await billing.buySubscription(
        productId: 'gigblow_circle_platinum_yearly',
        circleId: 'c1',
      );
      store.purchaseEvents.add(
        [
          store.purchase(
            'gigblow_circle_platinum_yearly',
            PurchaseStatus.purchased,
          ),
        ],
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(billing.purchasedTier, tierPlatinum);

      // A fresh service on the same (mock) prefs restores it.
      final billing2 = BillingService(
        store: _FakeStore(productIds: allBillingProductIds),
      );
      await billing2.initialize();
      expect(billing2.purchasedTier, tierPlatinum);
      expect(billing2.playTierForCircle('c1'), tierPlatinum);
    });
  });

  group('v0.6.43 — FamilyService cap follows the Play grant', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
    });

    Future<BillingService> goldGrantFor(String circleId) async {
      final store = _FakeStore(productIds: allBillingProductIds);
      final billing = BillingService(store: store);
      await billing.initialize();
      await billing.buySubscription(
        productId: 'gigblow_circle_gold_yearly',
        circleId: circleId,
      );
      store.purchaseEvents.add(
        [store.purchase('gigblow_circle_gold_yearly', PurchaseStatus.purchased)],
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      return billing;
    }

    CircleInfo circle({CirclePlan? plan}) => CircleInfo(
          id: 'c1',
          name: 'apna ghr',
          role: 'parent',
          inviteCode: '660287',
          plan: plan,
        );

    test('no Play grant, no plan: cap is 10', () {
      final family = FamilyService()..attachSync(_FakeSync(circle()));
      expect(family.memberCap, 10);
    });

    test('Play Gold grant for the active circle: cap is 20', () async {
      final billing = await goldGrantFor('c1');
      final family = FamilyService()
        ..attachSync(_FakeSync(circle()))
        ..attachBilling(billing);
      expect(family.memberCap, 20);
    });

    test('Play grant for ANOTHER circle does not raise this cap',
        () async {
      final billing = await goldGrantFor('c2');
      final family = FamilyService()
        ..attachSync(_FakeSync(circle()))
        ..attachBilling(billing);
      expect(family.memberCap, 10);
    });

    test('RTDB plan wins when it is higher (Platinum 40 > Gold 20)',
        () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final billing = await goldGrantFor('c1');
      final family = FamilyService()
        ..attachSync(_FakeSync(circle(
          plan: CirclePlan(
            tier: tierPlatinum,
            expiresAtMs: now + 30 * 24 * 60 * 60 * 1000,
            code: 'AAAAAAAAAAAA',
            redeemedBy: 'u1',
            redeemedAtMs: now,
          ),
        )))
        ..attachBilling(billing);
      expect(family.memberCap, 40);
    });
  });

  group('v0.6.43 — Plan screen: Play build vs sideload build', () {
    // The service groups above leave Play grants in the mock
    // prefs — reset them here, or the restored grant shows in
    // the current-plan card and tier texts match twice.
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
    });

    TrialService widgetTrial() => TrialService(
          deviceIdHashProvider: () async => 'hash-widget-phone',
        );

    Future<void> pumpPlan(
      WidgetTester tester, {
      BillingService? billing,
      bool? playBuildOverride,
      CircleInfo? circle,
    }) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final trial = widgetTrial();
      await trial.load();
      final sync = _FakeSync(
        circle ??
            const CircleInfo(
              id: 'c1',
              name: 'apna ghr',
              role: 'parent',
              inviteCode: '660287',
            ),
      );
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => LanguageService()),
            ChangeNotifierProvider.value(value: trial),
            ChangeNotifierProvider<BillingService>.value(
              value: billing ?? BillingService(),
            ),
            ChangeNotifierProvider<SyncService>.value(value: sync),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: PlanScreen(playBuildOverride: playBuildOverride),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tapTier(WidgetTester tester, String tierText) async {
      final row = find.text(tierText);
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
    }

    Future<BillingService> readyBilling() async {
      final billing = BillingService(
        store: _FakeStore(productIds: allBillingProductIds),
      );
      await billing.initialize();
      return billing;
    }

    testWidgets('Play build: tier offers Play subscribe, no '
        'WhatsApp / bank / methods anywhere', (tester) async {
      final billing = await readyBilling();
      await pumpPlan(tester, billing: billing, playBuildOverride: true);

      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      expect(find.text('Subscribe via Google Play'), findsOneWidget);
      expect(find.text('I want this plan'), findsNothing);
      expect(find.text('+92 306 7885985'), findsNothing);
      expect(find.text('Contact & pay'), findsNothing);
      expect(find.text('PK24UNIL0109000385644033'), findsNothing);
      expect(find.text('UNILPKKA'), findsNothing);
      expect(find.text('JazzCash debit card (Google Play)'), findsNothing);
      expect(find.text('PayPal (where available)'), findsNothing);
      expect(
        find.text(
          'Payment is handled securely by Google Play. Google charges your card, and you can cancel anytime in the Play Store.',
        ),
        findsWidgets,
      );
    });

    testWidgets('sideload build: v0.6.42 behaviour unchanged '
        '(WhatsApp + bank + methods)', (tester) async {
      await pumpPlan(tester, playBuildOverride: false);

      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      expect(find.text('I want this plan'), findsOneWidget);
      expect(find.text('Subscribe via Google Play'), findsNothing);
      expect(find.text('+92 306 7885985'), findsOneWidget);
      expect(find.text('PK24UNIL0109000385644033'), findsOneWidget);
      expect(find.text('JazzCash debit card (Google Play)'), findsOneWidget);
    });

    testWidgets('Play build: redeem field still visible (neutral)',
        (tester) async {
      await pumpPlan(tester, playBuildOverride: true);
      expect(find.text('Have a code?'), findsOneWidget);
      expect(find.text('Enter your activation code'), findsOneWidget);
    });

    testWidgets('Play build: missing tier product says so honestly',
        (tester) async {
      final billing = BillingService(
        store: _FakeStore(productIds: {AppConstants.billingProductId}),
      );
      await billing.initialize();
      await pumpPlan(tester, billing: billing, playBuildOverride: true);

      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      final button = find.text('Subscribe via Google Play');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(
        find.text(
          'This plan is not on Google Play yet — the owner needs to create it in Play Console first.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('Play build: full purchase grants Gold on screen',
        (tester) async {
      final store = _FakeStore(productIds: allBillingProductIds);
      final billing = BillingService(store: store);
      await billing.initialize();
      await pumpPlan(tester, billing: billing, playBuildOverride: true);

      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      final button = find.text('Subscribe via Google Play');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(store.bought, hasLength(1));
      expect(
        store.bought.single.productDetails.id,
        'gigblow_circle_gold_yearly',
      );

      store.purchaseEvents.add(
        [store.purchase('gigblow_circle_gold_yearly', PurchaseStatus.purchased)],
      );
      await tester.pumpAndSettle();

      // The price panel + the current-plan card both show Gold.
      expect(
        find.text(
          'Google Play subscription active — Gold plan on this circle for 1 year.',
        ),
        findsWidgets,
      );
      expect(find.text('Up to 20 members'), findsWidgets);
    });
  });
}
