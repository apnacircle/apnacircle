import '../l10n/strings.dart';

/// Circle / role clarity (v0.6.35, part 4) — pure helpers.
///
/// One account can be admin of one circle and a child in another,
/// so the UI must never show the raw stored role string
/// ('parent' / 'child' / ...) — it always shows the TRANSLATED
/// short label for that circle's role. Unknown, missing or
/// mistyped roles default safely to Member, never to a raw string
/// and never to Admin (an unknown role must not look privileged).
String circleRoleKey(String? role) {
  switch (role?.trim().toLowerCase()) {
    case 'parent':
    case 'admin':
      return 'circle_role_admin';
    case 'child':
      return 'circle_role_child';
    case 'elderly':
      return 'circle_role_elderly';
    case 'member':
    default:
      return 'circle_role_member';
  }
}

/// Translated short badge label for a circle role, e.g. 'Admin' /
/// 'ایڈمن'. Never returns the raw role string.
String circleRoleLabel(String? role, bool isUrdu) =>
    tr(isUrdu, circleRoleKey(role));

/// True only for the admin roles ('parent' / 'admin').
bool circleRoleIsAdmin(String? role) {
  final r = role?.trim().toLowerCase();
  return r == 'parent' || r == 'admin';
}

/// Map/home header line for the active circle, e.g.
/// 'apna ghr — you are Child in this circle'.
String activeCircleRoleText({
  required String circleName,
  required String? role,
  required bool isUrdu,
}) =>
    trf(isUrdu, 'circle_role_active', {
      'name': circleName,
      'role': circleRoleLabel(role, isUrdu),
    });
