/// GigBlow Circle — single source of truth for product decisions
/// made by Mujahid (21 Nov 2026). Change these only on his order.
class AppConstants {
  AppConstants._();

  /// Max family members in one circle. Server + UI both enforce it.
  static const int maxFamilyMembers = 10;

  /// Family plan, paid ONLY by the parent, whole family covered.
  static const String planPriceUsdPerYear = '\$5/year';
  static const double planPriceUsd = 5;

  /// Tiered per-circle plans (v0.6.39, user order 30 Nov 2026):
  /// Silver $5/year (10 members), Gold $10/year (20), Platinum
  /// $20/year (40). A circle WITHOUT a plan stays free with the
  /// 10-member cap — paid tiers only RAISE the cap, never lock
  /// anything. See lib/core/activation_code.dart for the logic.
  static const double planSilverUsd = 5;
  static const double planGoldUsd = 10;
  static const double planPlatinumUsd = 20;
  static const int maxSilverMembers = 10;
  static const int maxGoldMembers = 20;
  static const int maxPlatinumMembers = 40;

  /// One year of plan, in milliseconds (365 days).
  static const int planDurationMs = 365 * 24 * 60 * 60 * 1000;

  /// Google Play Billing product id for the Family plan (v0.5).
  /// The product must exist in Play Console before a REAL purchase
  /// works — until then the store reports "product not found" and
  /// the Plan screen says so honestly, never faking a charge.
  static const String billingProductId = 'gigblow_circle_family_yearly';

  /// Google Play Billing product ids for the tiered per-circle
  /// plans (v0.6.43, user order 6 Dec 2026 — "dono tareeqe se
  /// code mukammal karein"). These EXACT ids must be created in
  /// Play Console as yearly subscriptions, each with a 7-day
  /// free-trial offer, before a REAL tier purchase works. The
  /// app only launches the store's purchase flow — the trial
  /// itself is a Console-side offer, never invented in code.
  static const String billingSilverProductId = 'gigblow_circle_silver_yearly';
  static const String billingGoldProductId = 'gigblow_circle_gold_yearly';
  static const String billingPlatinumProductId =
      'gigblow_circle_platinum_yearly';

  /// Demo PIN for the web demo only. The real app forces the parent
  /// to set their own PIN on first run (PinService) — no default PIN.
  static const String demoPin = '1234';

  /// Google Play developer account fee (one-time, non-refundable,
  /// paid by Mujahid himself — never by the app / never by card here).
  static const String playStoreFee = '\$25 one-time';

  /// Closed testing required for a new personal Play account.
  static const int closedTestMinTesters = 12;
  static const int closedTestMinDays = 14;

  /// Location update policy: keep server cost inside the \$5/year
  /// plan (see family-location-app/PLAN.md). Update only when the
  /// member moved >= 50 m, at most every 60 s while moving.
  static const double minMoveMeters = 50;
  static const Duration minUpdateInterval = Duration(seconds: 60);

  /// Pakistan emergency number (1122). Auto-call is OFF by default
  /// and needs explicit parent opt-in per member (SOS settings).
  static const String emergencyNumberPk = '1122';

  /// Method-channel names (must match MainActivity.kt exactly).
  static const String callChannel = 'com.gigblow.circle/calls';
  static const String appLockChannel = 'com.gigblow.circle/applock';
  static const String smsChannel = 'com.gigblow.circle/sms';
  static const String deviceChannel = 'com.gigblow.circle/device';
  static const String deviceAdminChannel = 'com.gigblow.circle/deviceadmin';
  static const String simChannel = 'com.gigblow.circle/sim';
  static const String deviceOwnerChannel = 'com.gigblow.circle/deviceowner';
}
