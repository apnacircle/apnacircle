import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/activation_code.dart';
import '../core/app_colors.dart';
import '../core/language_service.dart';
import '../l10n/strings.dart';
import '../models/trial.dart';
import '../services/billing_service.dart';
import '../services/pin_service.dart';
import '../services/sync_service.dart';
import '../services/trial_service.dart';
import 'pin_gate_dialog.dart';

/// Play build flag (v0.6.43): `flutter build apk/appbundle
/// --dart-define=PLAY_BUILD=true` sets this. The Play build
/// sells tiers ONLY through Google Play Billing; the sideload
/// build (default, flag off) keeps the v0.6.42 off-app route
/// (WhatsApp + bank details + activation codes). Compile-time
/// const, so the dead branch is tree-shaken out of each build.
const bool kPlayBuild = bool.fromEnvironment(
  'PLAY_BUILD',
  defaultValue: false,
);

/// Family plan screen.
///
/// \$5/year, paid ONLY by the parent, whole family covered, max 10
/// members. Payment methods are SHOWN (Pakistan + international)
/// but NO real payment is charged here except through Google Play
/// Billing (v0.5): the Subscribe button starts the real store
/// flow. Until the product exists in Play Console the store says
/// "product not found" and the screen says so honestly — a charge
/// is never faked and a purchase is never claimed without the
/// store confirming it.
///
/// 7-day free trial (22 Nov 2026): the parent taps "Start 7-day
/// free trial" once. The trial is ONCE PER PHONE (23 Nov 2026),
/// keyed by the hashed Android ID in the Realtime Database
/// (TrialService) in synced mode, or in local SharedPreferences
/// in demo mode. Reinstalling, or a new account on the same phone,
/// cannot restart it. After expiry the screen says so plainly and
/// asks to subscribe — the circle and its data are NOT deleted, and
/// no feature is silently locked by this screen (the app has no
/// paid-plan gate today).
///
/// v0.6.39 — tiered per-circle plans via activation codes: Silver
/// \$5/year (10 members), Gold \$10/year (20), Platinum \$20/year
/// (40). A circle WITHOUT a plan stays free with the 10-member cap
/// — a paid tier only RAISES the cap, never locks anything. The
/// buyer pays the owner OFF-app (e.g. WhatsApp + JazzCash /
/// Easypaisa), the owner generates a code here, the buyer enters
/// it in the "Have a code?" field, and the plan unlocks on the
/// ACTIVE circle for 1 year.
///
/// v0.6.42 — the tiers are tappable: tapping one shows its
/// price panel (price + member cap + how to pay) and an "I want
/// this plan" button that opens WhatsApp to the owner with the
/// plan message prefilled. The Contact & pay block below it shows
/// the owner's WhatsApp number and UBL bank details (user order
/// 5 Dec 2026 — "yehi number aur bank details dikhao"): an
/// international / card-holding buyer pays by bank transfer /
/// SWIFT, sends the proof on WhatsApp, and the owner generates
/// that tier's activation code. No card-payment button, no Play
/// Billing for tiers — the activation-code model is unchanged.
/// (That is the one in-app exception to the boundary below: the
/// owner himself ordered his own number + bank details shown, so
/// a buyer can pay him off-app and get a code.)
///
/// v0.6.43 — BOTH payment routes complete (user order 6 Dec
/// 2026 — "dono tareeqe se code mukammal karein"):
/// * SIDELOAD build (default): everything from v0.6.42 — the
///   tiers are tappable, "I want this plan" opens WhatsApp to
///   the owner, the Contact & pay block shows his number + UBL
///   bank details, and the buyer redeems the owner's code.
/// * PLAY build (`--dart-define=PLAY_BUILD=true`): the tiers
///   are sold ONLY through Google Play Billing — tapping a tier
///   offers "Subscribe via Google Play" for that tier's product
///   (`gigblow_circle_silver_yearly` / `gigblow_circle_gold_yearly` /
///   `gigblow_circle_platinum_yearly`, each a yearly subscription
///   with a 7-day free-trial offer in Play Console). The
///   WhatsApp button, the Contact & pay block and the
///   payment-methods list are HIDDEN in the Play build — they
///   steer to a non-Play payment, which Play forbids. The
///   neutral "Have a code?" redeem field stays visible in BOTH
///   builds (a code is not a payment link), and the PIN-gated
///   Generate section stays admin-only in both builds (the
///   owner still sells codes off-app, outside this app).
///
/// PLAY POLICY BOUNDARY (hard): this screen NEVER steers to a
/// non-Play payment — no button, link, webview or text pointing
/// to website payment, JazzCash/Easypaisa wallet payment, or any
/// external checkout. The only wallet mention is the how-to for
/// adding a JazzCash DEBIT CARD as a Google Play payment method
/// (that payment still flows through Play Billing, so it is
/// allowed). Wallet-payment instructions live OUTSIDE the app only.
/// In the Play build the methods list is hidden entirely, so
/// even that how-to cannot be read as steering.
class PlanScreen extends StatefulWidget {
  const PlanScreen({super.key, this.launchLink, this.playBuildOverride});

  /// Test hook / link opener: when null, url_launcher opens the
  /// link in the external app (WhatsApp). Tests pass a fake that
  /// records the URI instead of leaving the app.
  final Future<bool> Function(Uri uri)? launchLink;

  /// Test hook for the Play build flag: when null the
  /// compile-time [kPlayBuild] decides. Tests pass true/false
  /// to pump the Play / sideload screen without rebuilding.
  final bool? playBuildOverride;

  @override
  State<PlanScreen> createState() => _PlanScreenState();
}

class _PlanScreenState extends State<PlanScreen> {
  /// Play build (v0.6.43): the compile-time flag, unless a test
  /// overrode it through [PlanScreen.playBuildOverride].
  bool get _isPlayBuild => widget.playBuildOverride ?? kPlayBuild;

  /// Pakistan methods that can pay THROUGH Google Play (v0.6.39):
  /// only debit/credit cards are Play payment methods in Pakistan.
  /// A JazzCash WALLET payment is never offered here — the wallet
  /// instructions live outside the app (see the class doc).
  /// Shown ONLY in the sideload build (v0.6.43): the Play build
  /// hides the whole methods list (it steers outside Play).
  static const _pakistanMethods = [
    'JazzCash debit card (Google Play)',
    'Bank transfer / debit card',
  ];
  static const _internationalMethods = [
    'Visa / Mastercard',
    'Google Play billing',
    'PayPal (where available)',
  ];

  /// Owner contact for plan payment (user-confirmed 5 Dec 2026):
  /// WhatsApp +92 306 7885985 (from his AdSense profile) and the
  /// UBL account he already uses for GigMailer billing. Shown in
  /// the Contact & pay block so a buyer can pay by bank transfer
  /// / SWIFT and send the proof on WhatsApp.
  static const _ownerWhatsAppDisplay = '+92 306 7885985';
  static const _ownerWhatsAppIntl = '923067885985';
  static const _ownerBankName = 'United Bank Limited';
  static const _ownerAccountTitle = 'MUJAHID SIDDIQUE';
  static const _ownerIban = 'PK24UNIL0109000385644033';
  static const _ownerSwift = 'UNILPKKA';

  final _codeCtrl = TextEditingController();
  String? _selectedTier = tierSilver;
  // v0.6.42: the tier the CUSTOMER tapped to see its price.
  // Separate from [_selectedTier] — that one is the admin's
  // generate-code tier picker and must not move when a customer
  // just looks at a price. Null = no tier selected, panel hidden.
  String? _viewTier;
  bool _codesOpen = false;
  bool _codesBusy = false;
  bool _redeeming = false;
  List<ActivationCodeRecord>? _myCodes;
  String? _lastCode;

  @override
  void dispose() {
    _codeCtrl.dispose();
    super.dispose();
  }

  String _tierKey(String tier) => switch (tier) {
        tierGold => 'planTierGold',
        tierPlatinum => 'planTierPlatinum',
        _ => 'planTierSilver',
      };

  /// Short tier name for the price panel + WhatsApp message
  /// ("Gold", not the full "Gold — \$10/year · up to 20 members").
  String _tierNameKey(String tier) => switch (tier) {
        tierGold => 'planNameGold',
        tierPlatinum => 'planNamePlatinum',
        _ => 'planNameSilver',
      };

  @override
  Widget build(BuildContext context) {
    final lang = context.watch<LanguageService>();
    final trial = context.watch<TrialService>();
    final billing = context.watch<BillingService>();
    // SyncService is optional here: the trial tests (and demo
    // mode) pump this screen with only Language/Trial/Billing
    // provided. Without a sync there is no active circle, so the
    // plan card says "no circle" and the admin-only redeem /
    // generate sections stay hidden. In the real app SyncService
    // is always provided above this screen.
    SyncService? sync;
    try {
      sync = context.watch<SyncService>();
    } on ProviderNotFoundException {
      sync = null;
    }
    String t(String key) => tr(lang.isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(lang.isUrdu, key, args);
    final isAdmin = sync?.activeCircle?.isAdmin ?? false;

    // SingleChildScrollView (not ListView): the screen is short,
    // and every child must be IN the tree — the PIN-gated code
    // section sits below the fold, and a ListView only builds
    // what is on screen, so its buttons would be untappable (and
    // unfindable in tests) until scrolled to.
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
        // v0.6.40 Bold Sunset: the plan hero is a gradient card
        // (white text on purple -> pink -> orange).
        Container(
          decoration: const BoxDecoration(
            gradient: AppColors.sunsetDiagonalGradient,
            borderRadius: BorderRadius.all(Radius.circular(16)),
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(t('plan'),
                    style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                        color: Colors.white)),
                const SizedBox(height: 8),
                Text(t('planPrice'),
                    style: const TextStyle(
                        fontSize: 32,
                        fontWeight: FontWeight.bold,
                        color: Colors.white)),
                const SizedBox(height: 8),
                Text(t('planPaidByParent'),
                    style: const TextStyle(color: Colors.white)),
                Text(t('maxMembers'),
                    style: const TextStyle(color: Colors.white)),
                if (billing.isSubscribed) ...[
                  const SizedBox(height: 8),
                  Text(
                    t('subscribed'),
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        _currentPlanCard(context, sync, billing, lang.isUrdu),
        const SizedBox(height: 16),
        _tiersCard(t),
        const SizedBox(height: 16),
        // v0.6.42: the price panel for the tapped tier (or a hint
        // until a tier is tapped), then the Contact & pay block
        // (sideload build only — v0.6.43 hides it in the Play
        // build: it steers to a non-Play payment).
        if (_viewTier == null)
          Text(t('planTapHint'), textAlign: TextAlign.center)
        else
          _pricePanelCard(t, tf, isAdmin, sync?.activeCircle?.name,
              billing, sync?.activeCircleId),
        const SizedBox(height: 16),
        if (!_isPlayBuild) ...[
          _contactPayCard(t, tf, sync?.activeCircle?.name),
          const SizedBox(height: 16),
        ],
        if (isAdmin && sync != null) ...[
          _redeemCard(context, sync, t),
          const SizedBox(height: 16),
          _generateCodesCard(context, sync, t, tf),
          const SizedBox(height: 16),
        ],
        _trialCard(context, trial, billing, t),
        const SizedBox(height: 16),
        if (_isPlayBuild) ...[
          // Play build (v0.6.43): no methods list at all — the
          // whole block steers outside Play Billing. One line
          // says the payment goes through Google Play.
          Text(t('planPlayPaymentNote')),
        ] else ...[
          Text(t('paymentMethods'),
              style:
                  const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text(t('pakistan'),
              style: const TextStyle(fontWeight: FontWeight.bold)),
          for (final m in _pakistanMethods) ListTile(title: Text(m)),
          Text(t('planJazzcashCardHowto')),
          Text(t('international'),
              style: const TextStyle(fontWeight: FontWeight.bold)),
          for (final m in _internationalMethods) ListTile(title: Text(m)),
          const SizedBox(height: 8),
          Text(t('noRealPayment')),
        ],
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => billing.restorePurchases(),
          child: Text(t('restorePurchases')),
        ),
        ],
      ),
    );
  }

  /// The ACTIVE circle's plan (v0.6.39): tier + member cap +
  /// expiry, or "no paid plan" (free, 10), or "expired" (back to
  /// 10 — existing members stay, the text says so).
  ///
  /// v0.6.43: a tier bought through Google Play is ALSO shown
  /// here (local grant on this phone — the RTDB plan only
  /// changes via an activation code, so other phones do not see
  /// it; the cap on this phone does move).
  Widget _currentPlanCard(
    BuildContext context,
    SyncService? sync,
    BillingService billing,
    bool isUrdu,
  ) {
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final circle = sync?.activeCircle;
    final playTier = circle == null
        ? null
        : billing.playTierForCircle(circle.id);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('planCurrent'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (circle == null) ...[
              Text(t('planNoCircle')),
            ] else if (circle.plan != null) ...[
              Text(circle.name,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(t(_tierKey(circle.plan!.tier))),
              Text(tf('planMembersUpTo', {
                'count': tierMemberCap(circle.plan!.tier).toString(),
              })),
              const SizedBox(height: 4),
              if (circle.plan!.isActiveAt(
                DateTime.now().millisecondsSinceEpoch,
              ))
                Text(
                  '${t('planExpiresOn')} ${DateFormat.yMMMd().format(
                    DateTime.fromMillisecondsSinceEpoch(
                      circle.plan!.expiresAtMs,
                    ),
                  )}',
                )
              else
                Text(
                  t('planExpired'),
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    color: Colors.red,
                  ),
                ),
            ] else if (playTier != null) ...[
              Text(circle.name,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(t(_tierKey(playTier))),
              Text(tf('planMembersUpTo', {
                'count': tierMemberCap(playTier).toString(),
              })),
              const SizedBox(height: 4),
              Text(
                tf('planPlayGranted', {
                  'tier': t(_tierNameKey(playTier)),
                }),
              ),
            ] else ...[
              Text(circle.name,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(t('planNone')),
            ],
          ],
        ),
      ),
    );
  }

  /// The three tiers + prices (v0.6.39). In the sideload build
  /// tiers are unlocked with an activation code (the Family plan
  /// above keeps the Play Billing path); in the Play build
  /// (v0.6.43) tapping a tier offers "Subscribe via Google Play"
  /// for that tier instead.
  ///
  /// v0.6.42: every tier row is tappable (full-row InkWell) —
  /// tapping one selects it and shows its price panel below.
  /// The text wraps inside the card (Expanded + softWrap): the
  /// Platinum row used to run outside its box on a narrow phone
  /// because the row was a plain Row with no wrapping.
  Widget _tiersCard(String Function(String) t) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('planTiers'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            // v0.6.40: each tier gets its own sunset colour.
            _tierRow(tierSilver, t),
            _tierRow(tierGold, t),
            _tierRow(tierPlatinum, t),
          ],
        ),
      ),
    );
  }

  /// One tappable tier row. Selected = that tier's sunset colour
  /// border + light tint + checkmark.
  Widget _tierRow(String tier, String Function(String) t) {
    final selected = _viewTier == tier;
    final color = AppColors.tierColor(tier);
    return InkWell(
      onTap: () => setState(() => _viewTier = tier),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? color : Colors.transparent,
            width: 2,
          ),
          color: selected ? color.withValues(alpha: 0.12) : null,
        ),
        child: Row(
          children: [
            Icon(Icons.star, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(t(_tierKey(tier)), softWrap: true)),
            if (selected) ...[
              const SizedBox(width: 8),
              Icon(Icons.check_circle, color: color),
            ],
          ],
        ),
      ),
    );
  }

  /// Price panel for the tapped tier (v0.6.42): the price BIG,
  /// the member cap, one short how-to-pay line, and the "I want
  /// this plan" button that opens WhatsApp to the owner with the
  /// plan message prefilled. The redeem card stays admin-only —
  /// a non-admin viewer is told only the circle head can redeem
  /// the code.
  ///
  /// v0.6.43: in the PLAY build the WhatsApp button is replaced
  /// by "Subscribe via Google Play" for this tier, and the
  /// how-to-pay line by the Play payment note — no off-app
  /// payment is offered or mentioned there.
  Widget _pricePanelCard(
    String Function(String) t,
    String Function(String, [Map<String, Object>]) tf,
    bool isAdmin,
    String? circleName,
    BillingService billing,
    String? circleId,
  ) {
    final tier = _viewTier!;
    final price = tierPriceUsd(tier);
    final cap = tierMemberCap(tier);
    final color = AppColors.tierColor(tier);
    final playTier = circleId == null
        ? null
        : billing.playTierForCircle(circleId);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t(_tierNameKey(tier)),
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: color)),
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text('\$$price',
                    style: const TextStyle(
                        fontSize: 32, fontWeight: FontWeight.bold)),
                const SizedBox(width: 6),
                Text(t('planPerYear'),
                    style: const TextStyle(fontSize: 16)),
              ],
            ),
            const SizedBox(height: 4),
            Text(tf('planMembersUpTo', {'count': cap.toString()})),
            const SizedBox(height: 8),
            if (_isPlayBuild) ...[
              if (playTier == tier)
                Text(
                  tf('planPlayGranted', {'tier': t(_tierNameKey(tier))}),
                  style: const TextStyle(fontWeight: FontWeight.bold),
                )
              else
                Text(t('planPlayPaymentNote')),
            ] else ...[
              Text(t('planHowToPay')),
              if (!isAdmin) ...[
                const SizedBox(height: 8),
                Text(t('planAdminOnlyRedeem'),
                    style: const TextStyle(fontWeight: FontWeight.bold)),
              ],
            ],
            const SizedBox(height: 12),
            if (_isPlayBuild)
              if (playTier == tier)
                FilledButton(
                  onPressed: null,
                  child: Text(t('subscribed')),
                )
              else
                SunsetButton(
                  onPressed: () =>
                      _subscribeTier(tier, circleId, billing, t),
                  child: Text(t('planSubscribePlay')),
                )
            else
              SunsetButton(
                onPressed: () =>
                    _wantThisPlan(t, tf, tier, price, cap, circleName),
                child: Text(t('planWantThis')),
              ),
          ],
        ),
      ),
    );
  }

  /// Subscribe to a tier through Google Play Billing (v0.6.43,
  /// Play build only). Every store state is shown honestly: a
  /// missing product or an unavailable store is a message, never
  /// a fake charge. On success the purchase stream fires and
  /// the screen rebuilds to show the granted tier.
  Future<void> _subscribeTier(
    String tier,
    String? circleId,
    BillingService billing,
    String Function(String) t,
  ) async {
    final productId = tierProductId(tier);
    if (productId == null || billing.tierProduct(tier) == null) {
      _showMessage(context, t('planPlayProductMissing'));
      return;
    }
    switch (billing.status) {
      case BillingStatus.unavailable:
        _showMessage(context, t('billingNotAvailable'));
        return;
      case BillingStatus.productMissing:
        _showMessage(context, t('planPlayProductMissing'));
        return;
      case BillingStatus.error:
        _showMessage(context, billing.error ?? t('billingError'));
        return;
      case BillingStatus.loading:
        return;
      case BillingStatus.purchasePending:
        _showMessage(context, t('planPlayPending'));
        return;
      case BillingStatus.ready:
      case BillingStatus.purchased:
        // Purchased here can mean the FAMILY plan (or another
        // tier) — it never blocks buying THIS tier. The button
        // itself is disabled when this tier is already granted.
        break;
    }
    final started = await billing.buySubscription(
      productId: productId,
      circleId: circleId,
    );
    if (!mounted) return;
    if (!started) {
      _showMessage(context, t('billingError'));
    }
    // On success the purchase stream fires and the screen rebuilds
    // to show the granted tier — nothing is claimed before the
    // store says so.
  }

  /// "I want this plan": WhatsApp to the owner with the plan
  /// message prefilled (plan + price/year + member cap + circle
  /// name when there is one). If the link cannot be opened
  /// (WhatsApp not installed / launch fails), fall back to
  /// copy-to-clipboard + a SnackBar — the customer still ends up
  /// with the exact message text in hand.
  Future<void> _wantThisPlan(
    String Function(String) t,
    String Function(String, [Map<String, Object>]) tf,
    String tier,
    int price,
    int cap,
    String? circleName,
  ) async {
    final message = _wantMessage(
      tf,
      t(_tierNameKey(tier)),
      price,
      cap,
      circleName,
    );
    final uri = Uri.parse(
      'https://wa.me/$_ownerWhatsAppIntl?text=${Uri.encodeComponent(message)}',
    );
    final opened = await _openLink(uri);
    if (opened) return;
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    await Clipboard.setData(ClipboardData(text: message));
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(content: Text(t('planMessageCopied'))),
    );
  }

  /// The ready-made message for the owner: plan name, price per
  /// year, member cap — plus the circle name when it is at hand,
  /// so the owner knows which circle the code is for.
  /// [tierName] is the localized short name ("Gold"), not the
  /// full tier line (which already carries price + cap).
  String _wantMessage(
    String Function(String, [Map<String, Object>]) tf,
    String tierName,
    int price,
    int cap,
    String? circleName,
  ) {
    final args = <String, Object>{
      'tier': tierName,
      'price': '\$$price',
      'cap': cap.toString(),
    };
    if (circleName == null) {
      return tf('planWantMessage', args);
    }
    return tf('planWantMessageCircle', {...args, 'circle': circleName});
  }

  /// Contact & pay block (v0.6.42, user order 5 Dec 2026): the
  /// owner's WhatsApp number (tappable — opens a chat; with the
  /// selected plan's message prefilled when a tier is tapped)
  /// and the UBL bank details for bank-transfer / SWIFT payment
  /// (each row tap-to-copy). The Pakistan methods list below
  /// stays exactly as it is — this block is an addition.
  Widget _contactPayCard(
    String Function(String) t,
    String Function(String, [Map<String, Object>]) tf,
    String? circleName,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('planContactTitle'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            InkWell(
              onTap: () => _openWhatsApp(t, tf, circleName),
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    const Icon(Icons.chat, color: Colors.green),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(_ownerWhatsAppDisplay,
                              style: TextStyle(
                                  fontWeight: FontWeight.bold)),
                          Text(t('planWhatsAppChat')),
                        ],
                      ),
                    ),
                    const Icon(Icons.open_in_new),
                  ],
                ),
              ),
            ),
            const Divider(),
            Text(t('planBankTitle'),
                style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            _copyRow(t('planBank'), _ownerBankName),
            _copyRow(t('planAccountTitle'), _ownerAccountTitle),
            _copyRow('IBAN', _ownerIban),
            _copyRow('SWIFT', _ownerSwift),
            const SizedBox(height: 8),
            Text(t('planBankNote')),
          ],
        ),
      ),
    );
  }

  /// One bank-detail row: label + value + copy icon. Tapping
  /// the row or the icon copies the value and confirms it.
  Widget _copyRow(String label, String value) {
    return InkWell(
      onTap: () => _copyText(value),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            SizedBox(width: 110, child: Text(label)),
            Expanded(
              child: Text(value,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
            ),
            const Icon(Icons.copy, size: 20),
          ],
        ),
      ),
    );
  }

  /// WhatsApp chat to the owner. When a tier is selected the
  /// plan message is prefilled; otherwise a plain chat opens.
  Future<void> _openWhatsApp(
    String Function(String) t,
    String Function(String, [Map<String, Object>]) tf,
    String? circleName,
  ) async {
    final tier = _viewTier;
    final String? message = tier == null
        ? null
        : _wantMessage(
            tf,
            t(_tierNameKey(tier)),
            tierPriceUsd(tier),
            tierMemberCap(tier),
            circleName,
          );
    final uri = message == null
        ? Uri.parse('https://wa.me/$_ownerWhatsAppIntl')
        : Uri.parse(
            'https://wa.me/$_ownerWhatsAppIntl?text=${Uri.encodeComponent(message)}',
          );
    final opened = await _openLink(uri);
    if (opened || !mounted) return;
    // Same fallback as "I want this plan": copy the message so
    // the customer still has it (or just the number, when no
    // tier is selected).
    final messenger = ScaffoldMessenger.of(context);
    await Clipboard.setData(
      ClipboardData(text: message ?? _ownerWhatsAppDisplay),
    );
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          t(message == null ? 'planCopied' : 'planMessageCopied'),
        ),
      ),
    );
  }

  /// Open a link externally (url_launcher), or the injected fake
  /// in tests. Never throws — false means "could not open".
  Future<bool> _openLink(Uri uri) async {
    final override = widget.launchLink;
    try {
      if (override != null) return await override(uri);
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  /// Copy [text] to the clipboard and confirm with a SnackBar.
  Future<void> _copyText(String text) async {
    final messenger = ScaffoldMessenger.of(context);
    final isUrdu = context.read<LanguageService>().isUrdu;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(content: Text(tr(isUrdu, 'planCopied'))),
    );
  }

  /// "Have a code?" (v0.6.39, admin only): the buyer enters the
  /// code the owner gave them off-app. On success the plan
  /// unlocks on the ACTIVE circle for 1 year; the screen rebuilds
  /// (SyncService notifies) to show the new plan above.
  Widget _redeemCard(
    BuildContext context,
    SyncService sync,
    String Function(String) t,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('code_title'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            TextField(
              controller: _codeCtrl,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(
                labelText: t('code_hint'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            SunsetButton(
              onPressed: _redeeming ? null : () => _redeem(context, sync, t),
              child: Text(t('code_redeem')),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _redeem(
    BuildContext context,
    SyncService sync,
    String Function(String) t,
  ) async {
    setState(() => _redeeming = true);
    final (ok, err) = await sync.redeemActivationCode(_codeCtrl.text);
    if (!context.mounted) return;
    setState(() => _redeeming = false);
    if (ok) {
      _codeCtrl.clear();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(t('code_redeemed'))),
      );
    } else {
      _showMessage(context, t(err ?? 'code_failed'));
    }
  }

  /// Generate activation codes (v0.6.39, admin only). Opening the
  /// section needs the parent PIN (askParentPinForCodes) and the
  /// first opener claims code-admin (first-claim-wins, see
  /// SyncService.claimCodeAdmin). The owner then picks a tier,
  /// generates a code, copies it and sends it to the buyer
  /// privately. The list below shows every code generated by
  /// this owner, with its status.
  Widget _generateCodesCard(
    BuildContext context,
    SyncService sync,
    String Function(String) t,
    String Function(String, [Map<String, Object>]) tf,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('code_generateTitle'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(t('code_generateNote')),
            const SizedBox(height: 12),
            if (!_codesOpen)
              SunsetButton(
                onPressed:
                    _codesBusy ? null : () => _openCodes(context, sync, t),
                child: Text(t('code_generateTitle')),
              ),
            if (_codesOpen) ...[
              DropdownButton<String>(
                value: _selectedTier,
                items: [
                  for (final tier in [tierSilver, tierGold, tierPlatinum])
                    DropdownMenuItem(
                      value: tier,
                      child: Text(t(_tierKey(tier))),
                    ),
                ],
                onChanged: (v) => setState(() => _selectedTier = v),
              ),
              const SizedBox(height: 8),
              SunsetButton(
                onPressed:
                    _codesBusy ? null : () => _generate(context, sync, t),
                child: Text(t('code_generate')),
              ),
              if (_lastCode != null) ...[
                const SizedBox(height: 12),
                SelectableText(
                  formatActivationCode(_lastCode!),
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                TextButton(
                  onPressed: () => _copyCode(_lastCode!, t),
                  child: Text(t('code_copy')),
                ),
              ],
              const SizedBox(height: 12),
              Text(t('code_myCodes'),
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              if (_myCodes == null || _myCodes!.isEmpty)
                Text(t('code_noCodesYet'))
              else
                for (final record in _myCodes!)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(formatActivationCode(record.code)),
                    subtitle: Text(
                      record.isUsed
                          ? tf('code_usedBy', {
                              'circle': _circleName(
                                sync,
                                record.circleId,
                              ),
                            })
                          : t('code_unused'),
                    ),
                    trailing: IconButton(
                      icon: const Icon(Icons.copy),
                      tooltip: t('code_copy'),
                      onPressed: () => _copyCode(record.code, t),
                    ),
                  ),
            ],
          ],
        ),
      ),
    );
  }

  String _circleName(SyncService sync, String? circleId) {
    if (circleId == null) return '?';
    for (final c in sync.myCircles) {
      if (c.id == circleId) return c.name;
    }
    return circleId;
  }

  Future<void> _openCodes(
    BuildContext context,
    SyncService sync,
    String Function(String) t,
  ) async {
    final pin = context.read<PinService>();
    await askParentPinForCodes(
      context,
      sync: sync,
      pin: pin,
      onUnlocked: () => unawaited(_claimAndLoadCodes(context, sync, t)),
    );
  }

  Future<void> _claimAndLoadCodes(
    BuildContext context,
    SyncService sync,
    String Function(String) t,
  ) async {
    setState(() => _codesBusy = true);
    final claimed = await sync.claimCodeAdmin();
    if (!context.mounted) return;
    if (!claimed) {
      setState(() => _codesBusy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(t('code_claimedByOther'))),
      );
      return;
    }
    final codes = await sync.fetchMyCodes();
    if (!context.mounted) return;
    setState(() {
      _codesBusy = false;
      _codesOpen = true;
      _myCodes = codes;
    });
  }

  Future<void> _generate(
    BuildContext context,
    SyncService sync,
    String Function(String) t,
  ) async {
    final tier = _selectedTier ?? tierSilver;
    setState(() => _codesBusy = true);
    final (code, err) = await sync.generateActivationCode(tier);
    final codes = await sync.fetchMyCodes();
    if (!context.mounted) return;
    setState(() => _codesBusy = false);
    if (code == null) {
      _showMessage(context, t(err ?? 'code_generateFailed'));
      return;
    }
    setState(() {
      _lastCode = code;
      _myCodes = codes;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(t('code_generated'))),
    );
  }

  Future<void> _copyCode(String code, String Function(String) t) async {
    // Capture the messenger BEFORE the await — no BuildContext
    // use across the async gap at all.
    final messenger = ScaffoldMessenger.of(context);
    await Clipboard.setData(
      ClipboardData(text: formatActivationCode(code)),
    );
    messenger.showSnackBar(
      SnackBar(content: Text(t('code_copied'))),
    );
  }

  Widget _trialCard(
    BuildContext context,
    TrialService trial,
    BillingService billing,
    String Function(String) t,
  ) {
    final status = trial.status;
    final endsAt = trial.state.endsAt;
    final endDate = endsAt == null
        ? '—'
        : DateFormat.yMMMd().format(endsAt);

    return Card(
      color: status == TrialStatus.expired
          ? Colors.orange.shade50
          : Colors.green.shade50,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('trialTitle'),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (status == TrialStatus.notStarted) ...[
              Text(t('trialNotStarted')),
              const SizedBox(height: 12),
              SunsetButton(
                onPressed: () => _startTrial(context, trial, t),
                child: Text(t('startTrial')),
              ),
              const SizedBox(height: 8),
              _subscribeButton(context, billing, t, filled: false),
            ] else if (status == TrialStatus.active) ...[
              Text(t('trialActive'),
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(
                '${trial.daysRemaining} ${t('daysLeft')}',
                style: const TextStyle(
                    fontSize: 24, fontWeight: FontWeight.bold),
              ),
              Text('${t('trialEndsOn')} $endDate'),
              const SizedBox(height: 12),
              _subscribeButton(context, billing, t, filled: false),
            ] else ...[
              Text(t('trialExpired'),
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(t('trialExpiredNote')),
              const SizedBox(height: 12),
              _subscribeButton(context, billing, t, filled: true),
            ],
          ],
        ),
      ),
    );
  }

  /// The Subscribe button, wired to real Play Billing (v0.5).
  /// Every store state is shown honestly: a missing product or
  /// an unavailable store is a message, never a fake charge.
  Widget _subscribeButton(
    BuildContext context,
    BillingService billing,
    String Function(String) t, {
    required bool filled,
  }) {
    if (billing.isSubscribed) {
      return FilledButton(
        onPressed: null,
        child: Text(t('subscribed')),
      );
    }
    final label = billing.status == BillingStatus.purchasePending
        ? t('billingPending')
        : t('buyNow');
    final onPressed = billing.status == BillingStatus.loading ||
            billing.status == BillingStatus.purchasePending
        ? null
        : () => _onSubscribe(context, billing, t);
    final button = filled
        ? SunsetButton(onPressed: onPressed, child: Text(label))
        : OutlinedButton(onPressed: onPressed, child: Text(label));
    return button;
  }

  Future<void> _onSubscribe(
    BuildContext context,
    BillingService billing,
    String Function(String) t,
  ) async {
    switch (billing.status) {
      case BillingStatus.unavailable:
        _showMessage(context, t('billingNotAvailable'));
        return;
      case BillingStatus.productMissing:
        _showMessage(context, t('billingProductMissing'));
        return;
      case BillingStatus.error:
        _showMessage(context, billing.error ?? t('billingError'));
        return;
      case BillingStatus.loading:
      case BillingStatus.purchasePending:
      case BillingStatus.purchased:
        return;
      case BillingStatus.ready:
        break;
    }
    final started = await billing.buySubscription();
    if (!context.mounted) return;
    if (!started) {
      _showMessage(context, t('billingError'));
    }
    // On success the purchase stream fires and the screen rebuilds
    // to "Subscribed" — nothing is claimed before the store says so.
  }

  void _showMessage(BuildContext context, String message) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _startTrial(
    BuildContext context,
    TrialService trial,
    String Function(String) t,
  ) async {
    final ok = await trial.startTrial();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? t('trialStarted') : t('trialAlreadyUsed')),
      ),
    );
  }
}
