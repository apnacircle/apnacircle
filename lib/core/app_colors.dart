import 'package:flutter/material.dart';

/// Bold Sunset palette (v0.6.40 redesign).
///
/// The app used to run on ONE green seed colour
/// (`ColorScheme.fromSeed(seedColor: 0xFF0B7A45)`), which made every
/// screen look the same — plain and strict. Bold Sunset gives every
/// section its own colour while keeping one shared gradient for
/// headers and primary buttons, so the app reads as one family
/// instead of six different apps.
///
/// SEMANTIC COLOURS STAY: green is ONLY for online/safe states,
/// red ONLY for danger/SOS, orange ONLY for warnings. A sunset
/// colour never re-encodes a safety meaning — e.g. the SOS button
/// stays red, the online dot stays green, the map markers stay
/// green/grey (online/offline).
class AppColors {
  AppColors._();

  /// Deep purple — primary / Map tab.
  static const Color purple = Color(0xFF7C3AED);

  /// Secondary violet — Locks tab.
  static const Color violet = Color(0xFF6D28D9);

  /// Pink — secondary / Chat tab.
  static const Color pink = Color(0xFFEC4899);

  /// Orange — Alerts tab / warnings.
  static const Color orange = Color(0xFFF97316);

  /// Amber / gold — Plan tab.
  static const Color amber = Color(0xFFF59E0B);

  /// Plum — Settings tab.
  static const Color plum = Color(0xFF9D174D);

  /// Green is ONLY for online/safe states — never a brand colour.
  static const Color safeGreen = Color(0xFF16A34A);

  /// Purple -> pink -> orange. Headers, heroes and primary
  /// buttons. Left-to-right so the AppBar reads purple-first.
  static const LinearGradient sunsetGradient = LinearGradient(
    colors: [purple, pink, orange],
    begin: Alignment.centerLeft,
    end: Alignment.centerRight,
  );

  /// Same gradient, diagonal — for hero cards (Plan, onboarding).
  static const LinearGradient sunsetDiagonalGradient = LinearGradient(
    colors: [purple, pink, orange],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  /// Rounded gradient shell for a [SunsetButton].
  static const BoxDecoration sunsetButtonDecoration = BoxDecoration(
    gradient: sunsetGradient,
    borderRadius: BorderRadius.all(Radius.circular(20)),
  );

  /// Disabled buttons keep the same shape in flat grey.
  static final BoxDecoration disabledButtonDecoration = BoxDecoration(
    color: Colors.grey.shade300,
    borderRadius: const BorderRadius.all(Radius.circular(20)),
  );

  /// Per-section accent, by bottom-bar tab index.
  /// 0 Chat, 1 Map, 2 Alerts, 3 Locks, 4 Plan, 5 Settings.
  static Color tabColor(int tab) => switch (tab) {
        0 => pink,
        1 => purple,
        2 => orange,
        3 => violet,
        4 => amber,
        5 => plum,
        _ => purple,
      };

  /// Colours a member avatar is picked from (see avatar_letter).
  static const List<Color> avatarPalette = [
    purple,
    pink,
    orange,
    amber,
    violet,
  ];

  /// Tier colours (Plan screen): Silver violet, Gold amber,
  /// Platinum purple.
  static Color tierColor(String tier) => switch (tier) {
        'gold' => amber,
        'platinum' => purple,
        _ => violet,
      };
}

/// A primary action button with the sunset gradient.
///
/// Built AROUND a real [FilledButton] (not a custom tap target):
/// tests that find a FilledButton by its text keep working, and
/// the button keeps its disabled state, padding and semantics.
/// The gradient lives in the [DecoratedBox] behind the button;
/// the button itself is transparent so the gradient shows through.
/// When [onPressed] is null the shell turns flat grey.
class SunsetButton extends StatelessWidget {
  const SunsetButton({
    super.key,
    required this.onPressed,
    required this.child,
  });

  final VoidCallback? onPressed;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: onPressed == null
          ? AppColors.disabledButtonDecoration
          : AppColors.sunsetButtonDecoration,
      child: FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: Colors.transparent,
          disabledBackgroundColor: Colors.transparent,
          shadowColor: Colors.transparent,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(20)),
          ),
        ),
        child: child,
      ),
    );
  }
}
