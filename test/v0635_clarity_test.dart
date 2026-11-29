import 'package:apnacircle/core/circle_role.dart';
import 'package:apnacircle/l10n/strings.dart';
import 'package:flutter_test/flutter_test.dart';

/// v0.6.35 part 4 — circle / role clarity.
///
/// (a) Every circle row shows a translated role badge (Admin /
/// Child / Member / Elderly) — never the raw stored role string.
/// (b) The map/home header shows the active circle's name AND
/// the user's role in it, in both languages.
/// (c) Create-circle stays open to everyone and makes the creator
/// admin — verified by inspection (SyncService.createCircle writes
/// the member node with role 'parent'; CircleScreen's create form
/// has no role gate); no code change there, so no test here.
void main() {
  group('role badge label — translated, never raw', () {
    test('each known role maps to its translated label', () {
      expect(circleRoleLabel('parent', false), 'Admin');
      expect(circleRoleLabel('child', false), 'Child');
      expect(circleRoleLabel('member', false), 'Member');
      expect(circleRoleLabel('elderly', false), 'Elderly');
      expect(circleRoleLabel('parent', true), 'ایڈمن');
      expect(circleRoleLabel('child', true), 'بچہ');
      expect(circleRoleLabel('member', true), 'ممبر');
      expect(circleRoleLabel('elderly', true), 'بزرگ');
    });

    test('labels never contain the raw stored strings', () {
      for (final role in ['parent', 'child', 'member', 'elderly']) {
        for (final isUrdu in [false, true]) {
          expect(circleRoleLabel(role, isUrdu), isNot(contains(role)));
        }
      }
      // 'parent' in particular must not leak as 'Parent' either.
      expect(circleRoleLabel('parent', false), isNot(contains('Parent')));
    });

    test('case / whitespace tolerant', () {
      expect(circleRoleLabel('Parent', false), 'Admin');
      expect(circleRoleLabel(' CHILD ', false), 'Child');
      expect(circleRoleLabel('ADMIN', false), 'Admin');
    });

    test('unknown / missing role defaults safely to Member, never Admin', () {
      for (final bad in [null, '', ' ', 'superadmin', 'owner', 'xyz']) {
        expect(circleRoleLabel(bad, false), 'Member');
        expect(circleRoleLabel(bad, true), 'ممبر');
        expect(circleRoleIsAdmin(bad), isFalse);
      }
    });

    test('only parent/admin count as admin', () {
      expect(circleRoleIsAdmin('parent'), isTrue);
      expect(circleRoleIsAdmin('admin'), isTrue);
      expect(circleRoleIsAdmin('child'), isFalse);
      expect(circleRoleIsAdmin('member'), isFalse);
      expect(circleRoleIsAdmin('elderly'), isFalse);
    });

    test('same user, different circles: admin in one, child in another', () {
      // The whole point of part 4: the badge is per-circle.
      expect(circleRoleLabel('parent', false), 'Admin');
      expect(circleRoleLabel('child', false), 'Child');
      expect(circleRoleLabel('parent', false),
          isNot(circleRoleLabel('child', false)));
    });
  });

  group('active-circle header line', () {
    test('English: name + role', () {
      expect(
        activeCircleRoleText(
            circleName: 'apna ghr', role: 'child', isUrdu: false),
        'apna ghr — you are Child in this circle',
      );
      expect(
        activeCircleRoleText(
            circleName: 'Doston', role: 'parent', isUrdu: false),
        'Doston — you are Admin in this circle',
      );
    });

    test('Urdu: name + role', () {
      expect(
        activeCircleRoleText(
            circleName: 'apna ghr', role: 'child', isUrdu: true),
        'apna ghr — آپ اس سرکل میں بچہ ہیں',
      );
      expect(
        activeCircleRoleText(
            circleName: 'Doston', role: 'parent', isUrdu: true),
        'Doston — آپ اس سرکل میں ایڈمن ہیں',
      );
    });

    test('unknown role in the header still falls back to Member', () {
      expect(
        activeCircleRoleText(
            circleName: 'Family', role: '???', isUrdu: false),
        'Family — you are Member in this circle',
      );
    });

    test('all circle_role_ keys exist in both locales', () {
      for (final key in [
        'circle_role_admin',
        'circle_role_child',
        'circle_role_member',
        'circle_role_elderly',
        'circle_role_active',
      ]) {
        expect(tr(false, key), isNot(key));
        expect(tr(true, key), isNot(key));
      }
    });
  });
}
