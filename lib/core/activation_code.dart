import 'constants.dart';

/// Activation codes + tiered per-circle plans (v0.6.39, user order
/// 30 Nov 2026).
///
/// The problem: a Pakistani head often has NO Google Play payment
/// method — only JazzCash / Easypaisa. Play's rule forbids ANY
/// non-Play payment inside a Play-distributed app (no button,
/// link, webview or text steering to it), so the app can never
/// take a wallet payment itself. The manual flow instead:
///
///   buyer pays the owner OFF-app (e.g. WhatsApp + JazzCash /
///   Easypaisa) → owner generates a code in the app → buyer enters
///   the code in the app → the plan unlocks on THAT circle for
///   1 year from redemption.
///
/// Tiers (per circle, per year, head pays for his own circle):
/// Silver \$5 (10 members), Gold \$10 (20), Platinum \$20 (40).
/// A circle WITHOUT a plan stays exactly as today — free, cap 10.
/// A paid tier only RAISES the cap and records the plan; it never
/// deletes data and never kicks members. An expired plan falls
/// back to cap 10; existing members stay, no new joins beyond 10.
///
/// PLAY POLICY BOUNDARY (hard): nothing in the app steers to a
/// non-Play payment. Allowed in-app: tier names + prices, Play
/// Billing subscribe buttons, the neutral "Have a code?" field,
/// and how-to text for adding a JazzCash DEBIT CARD as a Google
/// Play payment method (that payment still flows through Play
/// Billing). Wallet-payment instructions live OUTSIDE the app only.
///
/// This file is pure (no Firebase import) so it is unit-testable.
/// The RTDB shape + rules live in database.rules.json (v8) and
/// FIREBASE_SETUP.md §2.

/// The three paid tiers. The string is what is stored in RTDB
/// (`activationCodes/{code}/plan` and `circles/{id}/info/plan/tier`).
const String tierSilver = 'silver';
const String tierGold = 'gold';
const String tierPlatinum = 'platinum';

/// True for a known tier string, false for null / anything else.
bool isValidTier(String? tier) =>
    tier == tierSilver || tier == tierGold || tier == tierPlatinum;

/// Member cap for a tier: silver 10, gold 20, platinum 40.
/// Unknown / missing tier = 10 (the free cap).
int tierMemberCap(String? tier) {
  switch (tier) {
    case tierGold:
      return AppConstants.maxGoldMembers;
    case tierPlatinum:
      return AppConstants.maxPlatinumMembers;
    case tierSilver:
    default:
      return AppConstants.maxSilverMembers;
  }
}

/// Price (USD per year) for a tier: silver 5, gold 10, platinum
/// 20. Unknown / missing tier = 5 (the Silver price). The Plan
/// screen shows this next to the cap when a tier is tapped.
int tierPriceUsd(String? tier) {
  switch (tier) {
    case tierGold:
      return 10;
    case tierPlatinum:
      return 20;
    case tierSilver:
    default:
      return 5;
  }
}

/// Google Play Billing product id for a tier (v0.6.43) — the
/// exact id that must exist in Play Console as a yearly
/// subscription. Unknown / missing tier = null (no product).
String? tierProductId(String? tier) {
  switch (tier) {
    case tierSilver:
      return AppConstants.billingSilverProductId;
    case tierGold:
      return AppConstants.billingGoldProductId;
    case tierPlatinum:
      return AppConstants.billingPlatinumProductId;
    default:
      return null;
  }
}

/// Tier for a Google Play Billing product id, or null when it is
/// not one of the three tier products (e.g. the family product
/// `gigblow_circle_family_yearly` is NOT a tier).
String? productIdTier(String productId) {
  if (productId == AppConstants.billingSilverProductId) return tierSilver;
  if (productId == AppConstants.billingGoldProductId) return tierGold;
  if (productId == AppConstants.billingPlatinumProductId) {
    return tierPlatinum;
  }
  return null;
}

/// All Play Billing product ids the app queries (v0.6.43): the
/// family plan plus the three tier subscriptions.
const Set<String> allBillingProductIds = {
  AppConstants.billingProductId,
  AppConstants.billingSilverProductId,
  AppConstants.billingGoldProductId,
  AppConstants.billingPlatinumProductId,
};

/// One year of plan, in milliseconds (365 days).
const int planDurationMs = AppConstants.planDurationMs;

/// Expiry for a plan redeemed at [redeemedAtMs] (epoch ms).
int planExpiryMs(int redeemedAtMs) => redeemedAtMs + planDurationMs;

/// True when the plan is still live at [nowMs] (epoch ms).
bool isPlanActive({required int? expiresAtMs, required int nowMs}) =>
    expiresAtMs != null && nowMs < expiresAtMs;

/// The member cap a circle effectively has right now: the tier cap
/// while its plan is active, otherwise the free cap (10). A null
/// plan = no plan = 10.
int effectiveMemberCap(CirclePlan? plan, {DateTime? now}) {
  final at = (now ?? DateTime.now()).millisecondsSinceEpoch;
  if (plan == null || !plan.isActiveAt(at)) {
    return AppConstants.maxFamilyMembers;
  }
  return tierMemberCap(plan.tier);
}

/// Activation-code alphabet: 31 unambiguous characters.
/// Excluded: 0/O, 1/I, and L (looks like 1/I in many fonts).
/// A 12-char code from this alphabet is unguessable
/// (31^12 ≈ 8e17 combinations) — the code IS the credential, the
/// same as the 6-digit invite code, only longer.
const String activationCodeAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

/// Length of an activation code (raw, without dashes).
const int activationCodeLength = 12;

/// Generate a 12-char activation code. [randomInt] is injectable
/// for tests (same shape as FirebaseConfig.newInviteCode).
/// Named `newActivationCode` (not `generateActivationCode`) so it
/// never collides with SyncService.generateActivationCode.
String newActivationCode([int Function(int max)? randomInt]) {
  final r = randomInt ?? _defaultRandom;
  final buf = StringBuffer();
  for (var i = 0; i < activationCodeLength; i++) {
    buf.write(activationCodeAlphabet[r(activationCodeAlphabet.length)]);
  }
  return buf.toString();
}

int _defaultRandom(int max) =>
    DateTime.now().microsecondsSinceEpoch % max;

/// Display form: XXXX-XXXX-XXXX.
String formatActivationCode(String code) {
  final clean = normalizeActivationCode(code);
  final buf = StringBuffer();
  for (var i = 0; i < clean.length; i++) {
    if (i > 0 && i % 4 == 0) buf.write('-');
    buf.write(clean[i]);
  }
  return buf.toString();
}

/// Normalize what the buyer typed: upper-case, dashes and spaces
/// stripped. Unknown characters are KEPT so validation can reject
/// them (a silent strip would turn a typo into a different code).
String normalizeActivationCode(String input) => input
    .toUpperCase()
    .replaceAll('-', '')
    .replaceAll(' ', '')
    .replaceAll('\n', '')
    .trim();

/// True when [input] (dashes/spaces tolerated) is a well-formed
/// 12-char code from the alphabet. This checks SHAPE only — a
/// well-formed code may still be unknown or already used (the
/// server decides that).
bool isValidActivationCodeFormat(String input) {
  final clean = normalizeActivationCode(input);
  if (clean.length != activationCodeLength) return false;
  for (var i = 0; i < clean.length; i++) {
    if (!activationCodeAlphabet.contains(clean[i])) return false;
  }
  return true;
}

/// First-claim-wins for the code-admin (v0.6.39): the owner claims
/// the `admins` node once, on any phone. [adminsNodeExists] is
/// whether ANY admin has claimed yet. Pure — the RTDB rule
/// enforces the same thing server-side.
bool canClaimCodeAdmin({required bool adminsNodeExists}) =>
    !adminsNodeExists;

/// Redemption guards, checked from the live code record before
/// step 1 of the two-step redeem. Returns the l10n error key, or
/// null when the redemption may proceed. Order matters: no circle
/// first (nothing to redeem onto), then not-admin, then the code
/// itself (unknown before used — never tell a stranger which
/// codes exist). A code consumed by me for THIS circle never
/// reaches this guard — that is a recovery, see
/// [isRecoveryRedeem].
String? redemptionGuard({
  required bool hasCircle,
  required bool isAdmin,
  required bool codeExists,
  required bool codeUsed,
}) {
  if (!hasCircle) return 'code_noCircle';
  if (!isAdmin) return 'code_notAdmin';
  if (!codeExists) return 'code_unknown';
  if (codeUsed) return 'code_used';
  return null;
}

/// Recovery check for the two-step redeem (v0.6.39 fix): a code
/// already consumed BY ME for THIS circle is not "used" — it is
/// a step-1-done / step-2-pending redemption (the app crashed,
/// went offline or was killed between the two steps) that a
/// re-redeem must COMPLETE, not reject. Consumed by anyone else,
/// or for a different circle, stays "used" — one code, one
/// circle.
bool isRecoveryRedeem({
  required ActivationCodeRecord record,
  required String myUid,
  required String circleId,
}) =>
    record.usedBy == myUid && record.circleId == circleId;

/// Step-2 guard: may THIS plan be written for THIS circle from
/// THIS (committed) code record? Pure mirror of the RTDB rule on
/// `circles/{id}/info/plan` — the server is the authority and
/// enforces the same checks; this only fails fast locally and
/// lets the rule be unit-tested (there is no local RTDB rules
/// simulator — the rules themselves are verified in the Firebase
/// console). A plan naming an UNUSED code, another user's code, a
/// code consumed for a different circle, a wrong tier, or wrong
/// expiry math is refused.
bool isPlanWriteAllowedByCode({
  required CirclePlan plan,
  required ActivationCodeRecord code,
  required String myUid,
  required String circleId,
}) {
  final usedAt = code.usedAtMs;
  if (usedAt == null) return false;
  return code.usedBy == myUid &&
      code.circleId == circleId &&
      plan.tier == code.plan &&
      plan.code == code.code &&
      plan.redeemedBy == myUid &&
      plan.redeemedAtMs == usedAt &&
      plan.expiresAtMs == planExpiryMs(usedAt);
}

/// One activation code, as stored under `activationCodes/{code}`:
/// {plan, createdBy, createdAt, usedBy?, usedAt?, circleId?}.
/// `usedBy` is null until redeemed. The code string itself is the
/// RTDB key, never stored inside the record.
class ActivationCodeRecord {
  final String code;
  final String plan;
  final String createdBy;
  final int createdAtMs;
  final String? usedBy;
  final int? usedAtMs;
  final String? circleId;

  const ActivationCodeRecord({
    required this.code,
    required this.plan,
    required this.createdBy,
    required this.createdAtMs,
    this.usedBy,
    this.usedAtMs,
    this.circleId,
  });

  bool get isUsed => usedBy != null;

  Map<String, dynamic> toMap() => {
        'plan': plan,
        'createdBy': createdBy,
        'createdAt': createdAtMs,
        if (usedBy != null) 'usedBy': usedBy,
        if (usedAtMs != null) 'usedAt': usedAtMs,
        if (circleId != null) 'circleId': circleId,
      };

  /// Null when the map is not a code record at all (missing plan
  /// / creator / createdAt, or a bad tier) — callers treat that
  /// as "unknown code", never as a usable one.
  static ActivationCodeRecord? tryFromMap(
    dynamic value, {
    required String code,
  }) {
    if (value is! Map) return null;
    final plan = value['plan'];
    final createdBy = value['createdBy'];
    final createdAt = value['createdAt'];
    if (plan is! String ||
        !isValidTier(plan) ||
        createdBy is! String ||
        createdAt is! int) {
      return null;
    }
    return ActivationCodeRecord(
      code: code,
      plan: plan,
      createdBy: createdBy,
      createdAtMs: createdAt,
      usedBy: value['usedBy'] as String?,
      usedAtMs: value['usedAt'] as int?,
      circleId: value['circleId'] as String?,
    );
  }
}

/// A circle's paid plan, as stored under
/// `circles/{id}/info/plan`: {tier, expiresAt, code, redeemedBy,
/// redeemedAt}. `expiresAt` is epoch ms (redeemedAt + 365 days).
class CirclePlan {
  final String tier;
  final int expiresAtMs;
  final String code;
  final String redeemedBy;
  final int redeemedAtMs;

  const CirclePlan({
    required this.tier,
    required this.expiresAtMs,
    required this.code,
    required this.redeemedBy,
    required this.redeemedAtMs,
  });

  bool isActiveAt(int nowMs) =>
      isPlanActive(expiresAtMs: expiresAtMs, nowMs: nowMs);

  int get memberCap => tierMemberCap(tier);

  Map<String, dynamic> toMap() => {
        'tier': tier,
        'expiresAt': expiresAtMs,
        'code': code,
        'redeemedBy': redeemedBy,
        'redeemedAt': redeemedAtMs,
      };

  /// Null when the map is not a plan at all (missing tier /
  /// expiry / code / redeemer, or a bad tier) — callers treat
  /// that as "no plan" (free, cap 10), never as a paid tier.
  static CirclePlan? tryFromMap(dynamic value) {
    if (value is! Map) return null;
    final tier = value['tier'];
    final expiresAt = value['expiresAt'];
    final code = value['code'];
    final redeemedBy = value['redeemedBy'];
    final redeemedAt = value['redeemedAt'];
    if (tier is! String ||
        !isValidTier(tier) ||
        expiresAt is! int ||
        code is! String ||
        redeemedBy is! String ||
        redeemedAt is! int) {
      return null;
    }
    return CirclePlan(
      tier: tier,
      expiresAtMs: expiresAt,
      code: code,
      redeemedBy: redeemedBy,
      redeemedAtMs: redeemedAt,
    );
  }
}
