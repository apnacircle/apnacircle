import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/activation_code.dart';
import '../core/constants.dart';
import '../l10n/strings.dart';

/// Play Billing — Family plan $5/year (v0.5, 23 Nov 2026) +
/// tiered per-circle plans (v0.6.43, 6 Dec 2026).
///
/// Product ids (see AppConstants — these exact ids must exist in
/// Play Console before a REAL purchase works):
/// * Family: `gigblow_circle_family_yearly`
/// * Silver: `gigblow_circle_silver_yearly`
/// * Gold: `gigblow_circle_gold_yearly`
/// * Platinum: `gigblow_circle_platinum_yearly`
///
/// The 7-day free trial is a Console-side offer on each product —
/// the app only launches the store's purchase flow and never
/// invents a trial mechanism in code.
///
/// TWO payment routes live side by side (user order 6 Dec 2026 —
/// "dono tareeqe se code mukammal karein"):
/// * Play Billing (this service): the buyer taps a tier in the
///   Play build and subscribes through Google Play.
/// * Activation codes: the buyer pays the owner OFF-app and
///   redeems a code (see SyncService.redeemActivationCode).
///
/// HONEST LIMITS — read before promising anything to the user:
/// * A REAL purchase only works after the product exists in Play
///   Console AND the app is installed from Play (or a Play test
///   track). Until then the store reports "product not found" and
///   this service says so plainly — it NEVER fakes a charge and
///   NEVER claims a purchase succeeded when the store did not say so.
/// * The products must be created in Play Console by the account
///   owner (Mujahid) — that step is NOT part of this build (see
///   PLAY_LAUNCH_CHECKLIST.md).
/// * There is no server-side receipt verification yet: a Play
///   tier grant is the store's purchase stream + a LOCAL record
///   (tier + circle + bought-at, 1 year), exactly like the family
///   flag. The RTDB plan — and the cap on OTHER phones — only
///   changes via an activation code. The cap that matters (join
///   approval, on the head's phone) DOES move: FamilyService
///   takes the higher of the RTDB plan cap and this local grant.
/// * A grant is never cleared by a store read (same as the family
///   flag): a flaky store must never yank a paid tier. It ends
///   only when its 1 year runs out — a renewal re-confirms it
///   through the purchase stream.
/// * JazzCash / Easypaisa cannot pay for a Play subscription from
///   inside the app — Play Billing is the only in-app route. The
///   local payment methods are shown on the Plan screen for
///   information only in the sideload build (see README).
enum BillingStatus {
  /// Store / Play Billing not available on this device or build.
  unavailable,
  loading,
  ready,
  productMissing,
  error,
  purchasePending,
  purchased,
}

/// Pure entitlement logic — unit-tested without the store.
class BillingEntitlement {
  /// True when any purchase for [productId] is purchased/restored.
  /// Pending, error and canceled purchases do NOT count.
  static bool isSubscribed(
    List<PurchaseDetails> purchases,
    String productId,
  ) =>
      purchases.any(
        (p) =>
            p.productID == productId &&
            (p.status == PurchaseStatus.purchased ||
                p.status == PurchaseStatus.restored),
      );

  /// True when any purchase for [productId] is still pending.
  static bool hasPendingPurchase(
    List<PurchaseDetails> purchases,
    String productId,
  ) =>
      purchases.any(
        (p) =>
            p.productID == productId &&
            p.status == PurchaseStatus.pending,
      );
}

class BillingService extends ChangeNotifier {
  BillingService({InAppPurchase? store}) : _store = store ?? InAppPurchase.instance;

  final InAppPurchase _store;

  static const _subscribedKey = 'subscription_active_v1';
  static const _productKey = 'subscription_product_v1';

  /// Play tier grant (v0.6.43): the tier bought through Play
  /// Billing, the circle it was bought for, and when it was
  /// bought (epoch ms). The grant is 1 year from [boughtAtMs].
  static const _playTierKey = 'play_tier_v1';
  static const _playTierCircleKey = 'play_tier_circle_v1';
  static const _playTierBoughtKey = 'play_tier_bought_v1';

  BillingStatus _status = BillingStatus.loading;
  BillingStatus get status => _status;

  ProductDetails? _product;
  ProductDetails? get product => _product;

  /// Tier products the store actually returned (by product id).
  /// Empty until [initialize] runs; a missing tier product means
  /// that tier is not purchasable yet (not created in Console).
  final Map<String, ProductDetails> _tierProducts = {};
  Map<String, ProductDetails> get tierProducts =>
      Map.unmodifiable(_tierProducts);

  /// The tier product for [tier], or null when the store did not
  /// return it (not created in Play Console yet).
  ProductDetails? tierProduct(String tier) {
    final id = tierProductId(tier);
    return id == null ? null : _tierProducts[id];
  }

  String? _error;
  String? get error => _error;

  /// Locale for user-facing error strings. Set by [initialize];
  /// the purchase stream has no caller to pass one.
  bool _isUrdu = false;

  /// Locally stored entitlement (from the last confirmed purchase).
  bool _subscribed = false;
  bool get isSubscribed => _subscribed;

  /// The Play-bought tier (v0.6.43), or null when no tier was
  /// bought through Play Billing on this phone.
  String? _purchasedTier;
  String? get purchasedTier => _purchasedTier;

  /// The circle the Play tier was bought for (grants are
  /// per-circle, like activation codes).
  String? _purchasedTierCircleId;
  String? get purchasedTierCircleId => _purchasedTierCircleId;

  /// When the Play tier was bought (epoch ms) — the grant runs
  /// 1 year from here.
  int? _purchasedTierAtMs;
  int? get purchasedTierAtMs => _purchasedTierAtMs;

  /// Circle id passed to the latest tier purchase start — the
  /// purchase stream confirms later, and the grant is bound to
  /// this circle then.
  String? _pendingTierCircleId;

  StreamSubscription<List<PurchaseDetails>>? _sub;

  /// Connect to the store, restore past purchases and fetch the
  /// products. Safe to call in demo mode — it just reports
  /// [BillingStatus.unavailable] when there is no store.
  Future<void> initialize({bool isUrdu = false}) async {
    _isUrdu = isUrdu;
    final prefs = await SharedPreferences.getInstance();
    _subscribed = prefs.getBool(_subscribedKey) ?? false;
    _purchasedTier = prefs.getString(_playTierKey);
    _purchasedTierCircleId = prefs.getString(_playTierCircleKey);
    _purchasedTierAtMs = prefs.getInt(_playTierBoughtKey);
    // A stale stored tier (bad value, or expired) is not a
    // grant — drop it so it can never unlock anything.
    if (_purchasedTier != null &&
        (!isValidTier(_purchasedTier) ||
            playTierForCircle(_purchasedTierCircleId) == null)) {
      _purchasedTier = null;
      _purchasedTierCircleId = null;
      _purchasedTierAtMs = null;
    }
    try {
      final available = await _store.isAvailable();
      if (!available) {
        _set(BillingStatus.unavailable, tr(isUrdu, 'svc_billingUnavailable'));
        return;
      }
      _sub = _store.purchaseStream.listen(
        _onPurchases,
        onError: (_) =>
            _set(BillingStatus.error, tr(isUrdu, 'svc_billingStreamFailed')),
      );
      final response = await _store.queryProductDetails(
        allBillingProductIds,
      );
      if (response.error != null) {
        _set(BillingStatus.error, tr(isUrdu, 'svc_billingUnreachable'));
        return;
      }
      for (final details in response.productDetails) {
        if (details.id == AppConstants.billingProductId) {
          _product = details;
        } else if (productIdTier(details.id) != null) {
          _tierProducts[details.id] = details;
        }
      }
      if (_product == null && _tierProducts.isEmpty) {
        // No product exists in Play Console yet (expected
        // before launch). NOT an error to hide — the Plan screen
        // tells the user plainly.
        _set(
          BillingStatus.productMissing,
          tr(isUrdu, 'svc_billingProductMissing'),
        );
        return;
      }
      _set(
        _subscribed || _purchasedTier != null
            ? BillingStatus.purchased
            : BillingStatus.ready,
        null,
      );
    } catch (e) {
      _set(
        BillingStatus.error,
        trf(isUrdu, 'svc_billingFailed', {'e': e.toString()}),
      );
    }
  }

  /// The Play-bought tier for [circleId], or null when this
  /// phone has no live Play grant for that circle (never bought,
  /// bought for another circle, or the 1 year ran out). [nowMs]
  /// is injectable for tests.
  String? playTierForCircle(String? circleId, {int? nowMs}) {
    final tier = _purchasedTier;
    final boughtAt = _purchasedTierAtMs;
    if (tier == null || boughtAt == null) return null;
    if (circleId == null || _purchasedTierCircleId != circleId) {
      return null;
    }
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (now >= boughtAt + planDurationMs) return null;
    return tier;
  }

  void _onPurchases(List<PurchaseDetails> purchases) {
    if (BillingEntitlement.isSubscribed(
      purchases,
      AppConstants.billingProductId,
    )) {
      _markSubscribed(purchases);
      return;
    }
    // A tier purchase (any of the three) confirms the same way.
    for (final id in _tierProducts.keys) {
      if (BillingEntitlement.isSubscribed(purchases, id)) {
        final tier = productIdTier(id);
        if (tier != null) {
          unawaited(_markTierPurchased(tier, purchases));
          return;
        }
      }
    }
    if (BillingEntitlement.hasPendingPurchase(
      purchases,
      AppConstants.billingProductId,
    )) {
      _set(BillingStatus.purchasePending, null);
      return;
    }
    for (final id in _tierProducts.keys) {
      if (BillingEntitlement.hasPendingPurchase(purchases, id)) {
        _set(BillingStatus.purchasePending, null);
        return;
      }
    }
    for (final p in purchases) {
      if (p.status == PurchaseStatus.error) {
        _set(
          BillingStatus.error,
          tr(_isUrdu, 'svc_billingPurchaseFailed'),
        );
      }
      if (p.pendingCompletePurchase) {
        unawaited(_store.completePurchase(p));
      }
    }
  }

  Future<void> _markSubscribed(List<PurchaseDetails> purchases) async {
    _subscribed = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_subscribedKey, true);
    await prefs.setString(_productKey, AppConstants.billingProductId);
    for (final p in purchases) {
      if (p.pendingCompletePurchase) {
        await _store.completePurchase(p);
      }
    }
    _set(BillingStatus.purchased, null);
  }

  /// Record a confirmed tier purchase as a 1-year grant for the
  /// circle the purchase was started for (or the previously
  /// stored circle when a restore re-confirms it). Completes
  /// the purchase, persists the grant, and notifies.
  Future<void> _markTierPurchased(
    String tier,
    List<PurchaseDetails> purchases,
  ) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final circleId = _pendingTierCircleId ?? _purchasedTierCircleId;
    _pendingTierCircleId = null;
    _purchasedTier = tier;
    _purchasedTierCircleId = circleId;
    _purchasedTierAtMs = nowMs;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_playTierKey, tier);
    if (circleId != null) {
      await prefs.setString(_playTierCircleKey, circleId);
    } else {
      await prefs.remove(_playTierCircleKey);
    }
    await prefs.setInt(_playTierBoughtKey, nowMs);
    for (final p in purchases) {
      if (p.pendingCompletePurchase) {
        await _store.completePurchase(p);
      }
    }
    _set(BillingStatus.purchased, null);
  }

  /// Start the real Google Play purchase flow. [productId] null
  /// (the default) buys the Family plan — the v0.5 behaviour,
  /// unchanged. Pass a tier product id to buy that tier; [circleId]
  /// binds the grant to the active circle when the store
  /// confirms the purchase. Does nothing (and says so) when the
  /// product is missing or the store is unavailable. Returns
  /// false when no purchase was started.
  Future<bool> buySubscription({
    bool isUrdu = false,
    String? productId,
    String? circleId,
  }) async {
    final details = productId == null
        ? _product
        : _tierProducts[productId];
    if (details == null) return false;
    if (productId != null) _pendingTierCircleId = circleId;
    try {
      final ok = await _store.buyNonConsumable(
        purchaseParam: PurchaseParam(productDetails: details),
      );
      if (ok) _set(BillingStatus.purchasePending, null);
      return ok;
    } catch (e) {
      _set(
        BillingStatus.error,
        trf(isUrdu, 'svc_billingStartFailed', {'e': e.toString()}),
      );
      return false;
    }
  }

  /// Re-check past purchases (e.g. after reinstall / new phone).
  Future<void> restorePurchases({bool isUrdu = false}) async {
    try {
      await _store.restorePurchases();
    } catch (e) {
      _set(
        BillingStatus.error,
        trf(isUrdu, 'svc_billingRestoreFailed', {'e': e.toString()}),
      );
    }
  }

  void _set(BillingStatus status, String? error) {
    _status = status;
    _error = error;
    notifyListeners();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }
}
