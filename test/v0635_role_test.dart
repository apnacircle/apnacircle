import 'package:apnacircle/core/join_request.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/l10n/strings.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/join_request_service.dart';
import 'package:apnacircle/services/pin_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/widgets/join_request_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.6.35 part 1 — the PARENT decides the joiner's role at
/// approval.
///
/// Before: the join request carried no role at all, Allow only
/// flipped status -> approved, and the child's phone then joined
/// with a hardcoded 'child' — so every approved joiner became a
/// child no matter what they were. Now: the card shows the
/// proposed role, the parent picks child / member / elderly
/// before tapping Allow, approve() writes the PARENT-chosen role
/// onto the request node as `approvedRole`, and the child's phone
/// joins with that role (member node + users/{uid}/circles entry
/// via its own joinCircle call — the parent cannot write those
/// nodes itself under rules v7).
///
/// The live Firebase writes cannot run in a unit test, so the
/// service-level tests cover the pure update maps approve() /
/// deny() write, and the widget tests use a fake service (same
/// pattern as v0634_join_overlay_test.dart) that records the role
/// Allow was called with.
void main() {
  group('normalizeJoinRole (pure)', () {
    test('member / elderly / child pass through', () {
      expect(normalizeJoinRole('member'), 'member');
      expect(normalizeJoinRole('elderly'), 'elderly');
      expect(normalizeJoinRole('child'), 'child');
    });

    test('null / empty / unknown (incl. parent) -> child', () {
      expect(normalizeJoinRole(null), 'child');
      expect(normalizeJoinRole(''), 'child');
      expect(normalizeJoinRole('parent'), 'child');
      expect(normalizeJoinRole('admin'), 'child');
    });
  });

  group('JoinRequest role fields (pure)', () {
    JoinRequest req({
      String? role,
      String? approvedRole,
    }) =>
        JoinRequest(
          circleId: 'c1',
          uid: 'u1',
          name: 'Ali',
          phone: '03001234567',
          inviteCode: '482913',
          pinHashAttempt: 'x',
          requestedAtMs: 1000,
          role: role,
          approvedRole: approvedRole,
        );

    test('proposed role defaults to child when the request has none', () {
      expect(joinRequestProposedRole(req()), 'child');
      expect(joinRequestProposedRole(req(role: 'member')), 'member');
      expect(joinRequestProposedRole(req(role: 'elderly')), 'elderly');
      expect(joinRequestProposedRole(req(role: 'parent')), 'child');
    });

    test('approved role wins over the proposal; else proposal; else child',
        () {
      expect(joinRequestApprovedRole(req()), 'child');
      expect(
        joinRequestApprovedRole(req(role: 'member')),
        'member',
      );
      expect(
        joinRequestApprovedRole(
          req(role: 'member', approvedRole: 'elderly'),
        ),
        'elderly',
      );
      expect(
        joinRequestApprovedRole(req(approvedRole: 'bogus')),
        'child',
      );
    });

    test('toMap / fromMap round-trip keeps both roles', () {
      final original = req(role: 'elderly', approvedRole: 'member');
      final back = JoinRequest.fromMap('c1', 'u1', original.toMap());
      expect(back, isNotNull);
      expect(back!.role, 'elderly');
      expect(back.approvedRole, 'member');
      expect(joinRequestApprovedRole(back), 'member');
    });

    test('fromMap of a pre-v0.6.35 request (no role keys) -> child', () {
      final back = JoinRequest.fromMap('c1', 'u1', {
        'inviteCode': '482913',
        'name': 'Ali',
        'phone': '03001234567',
        'pinHashAttempt': 'x',
        'requestedAtMs': 1000,
        'status': 'pending',
      });
      expect(back, isNotNull);
      expect(back!.role, isNull);
      expect(back.approvedRole, isNull);
      expect(joinRequestProposedRole(back), 'child');
      expect(joinRequestApprovedRole(back), 'child');
      // And toMap of it writes no role keys (old nodes stay old).
      expect(back.toMap().containsKey('role'), isFalse);
      expect(back.toMap().containsKey('approvedRole'), isFalse);
    });
  });

  group('approveUpdate / denyUpdate (pure)', () {
    test('approve writes the PARENT-chosen role, not the proposal', () {
      final update = JoinRequestService.approveUpdate('member');
      expect(update['status'], 'approved');
      expect(update['approvedRole'], 'member');
      expect(update['decidedAtMs'], isA<int>());
    });

    test('approve normalises an invalid role to child', () {
      expect(
        JoinRequestService.approveUpdate('parent')['approvedRole'],
        'child',
      );
      expect(
        JoinRequestService.approveUpdate('')['approvedRole'],
        'child',
      );
    });

    test('deny is unchanged: no role, status denied, reason kept', () {
      final update = JoinRequestService.denyUpdate(
        JoinDenyReason.parentDenied,
      );
      expect(update['status'], 'denied');
      expect(update['reason'], JoinDenyReason.parentDenied);
      expect(update.containsKey('approvedRole'), isFalse);
      expect(update.containsKey('role'), isFalse);
      expect(update['decidedAtMs'], isA<int>());
    });
  });

  group('join_role_ l10n keys (both locales)', () {
    test('label + proposed line exist in English and Urdu', () {
      expect(tr(false, 'join_role_label'), 'Role');
      expect(tr(true, 'join_role_label'), 'رول');
      expect(
        trf(false, 'join_role_proposed', {'role': 'Member'}),
        'Requested role: Member',
      );
      expect(
        trf(true, 'join_role_proposed', {'role': 'ممبر'}),
        'درخواست کردہ رول: ممبر',
      );
    });
  });

  group('JoinRolePicker widget', () {
    Future<void> pumpPicker(
      WidgetTester tester, {
      required String role,
      required ValueChanged<String> onChanged,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: JoinRolePicker(
              isUrdu: false,
              role: role,
              onChanged: onChanged,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('shows the current role and reports a new pick',
        (tester) async {
      String? picked;
      await pumpPicker(
        tester,
        role: 'child',
        onChanged: (v) => picked = v,
      );
      expect(find.text('Role'), findsOneWidget);
      expect(find.text('Child'), findsOneWidget);

      await tester.tap(find.text('Member'));
      await tester.pump();
      expect(picked, 'member');
    });

    testWidgets('unknown role normalises to Child', (tester) async {
      await pumpPicker(tester, role: 'parent', onChanged: (_) {});
      expect(find.text('Child'), findsOneWidget);
    });

    testWidgets('role names are the onboarding words', (tester) async {
      await pumpPicker(tester, role: 'elderly', onChanged: (_) {});
      expect(find.text('Elderly'), findsOneWidget);
      expect(find.text('Child'), findsOneWidget);
      expect(find.text('Member'), findsOneWidget);
    });
  });

  group('overlay card applies the parent-chosen role on Allow', () {
    JoinRequest makeReq({
      String uid = 'u1',
      String name = 'Ali',
      String? role,
      String pinHashAttempt = 'x',
    }) =>
        JoinRequest(
          circleId: 'c1',
          uid: uid,
          name: name,
          phone: '03001234567',
          inviteCode: '482913',
          pinHashAttempt: pinHashAttempt,
          requestedAtMs: DateTime.now().millisecondsSinceEpoch,
          role: role,
        );

    Future<void> pumpOverlay(
      WidgetTester tester, {
      required JoinRequestService joinRequests,
      PinService? pin,
    }) async {
      final lang = LanguageService();
      final sync = SyncService(AuthService());
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: lang),
            ChangeNotifierProvider.value(value: sync),
            ChangeNotifierProvider.value(value: pin ?? PinService()),
            ChangeNotifierProvider.value(value: joinRequests),
          ],
          child: MaterialApp(
            builder: (context, child) => JoinRequestOverlay(
              child: child ?? const SizedBox.shrink(),
            ),
            home: const Scaffold(body: Text('behind')),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    Future<void> pickRole(WidgetTester tester, String label) async {
      await tester.tap(find.text(label));
      await tester.pump();
    }

    testWidgets('proposed role shown; changing it changes Allow',
        (tester) async {
      final fake = _FakeJoinRequests();
      fake.setSeeded([makeReq(role: 'member')]);
      await pumpOverlay(tester, joinRequests: fake);
      expect(find.text('Requested role: Member'), findsOneWidget);
      expect(find.text('Member'), findsOneWidget);

      await pickRole(tester, 'Elderly');
      await tester.tap(find.text('Allow'));
      await tester.pump();
      await tester.pump();
      expect(fake.approvedRoles, ['c1:u1:elderly']);
      expect(fake.approved, ['c1:u1']);
    });

    testWidgets('request with no role defaults the picker to Child',
        (tester) async {
      final fake = _FakeJoinRequests();
      fake.setSeeded([makeReq()]);
      await pumpOverlay(tester, joinRequests: fake);
      expect(find.text('Requested role: Child'), findsOneWidget);
      expect(find.text('Child'), findsOneWidget);

      await tester.tap(find.text('Allow'));
      await tester.pump();
      await tester.pump();
      expect(fake.approvedRoles, ['c1:u1:child']);
    });

    testWidgets('Deny is unchanged: no role is applied', (tester) async {
      final fake = _FakeJoinRequests();
      fake.setSeeded([makeReq(role: 'member')]);
      await pumpOverlay(tester, joinRequests: fake);

      // Change the picker first — Deny must still carry no role.
      await pickRole(tester, 'Elderly');
      await tester.tap(find.text('Deny'));
      await tester.pump();
      await tester.pump();
      expect(fake.denied, ['c1:u1']);
      expect(fake.approved, isEmpty);
      expect(fake.approvedRoles, isEmpty);
    });

    testWidgets('wrong-PIN "Allow anyway" applies the chosen role',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final pin = PinService();
      await pin.load();
      await pin.setPin('1234');
      final fake = _FakeJoinRequests();
      fake.setSeeded([
        makeReq(pinHashAttempt: PinService.hashPin('9999')),
      ]);
      await pumpOverlay(tester, joinRequests: fake, pin: pin);

      await pickRole(tester, 'Member');
      await tester.tap(find.text('Allow'));
      await tester.pump();
      expect(fake.approvedRoles, isEmpty);
      expect(find.text('Allow anyway'), findsOneWidget);

      await tester.tap(find.text('Allow anyway'));
      await tester.pump();
      await tester.pump();
      expect(fake.approvedRoles, ['c1:u1:member']);
    });
  });
}

/// Same fake as v0634_join_overlay_test.dart, plus the role Allow
/// was called with (v0.6.35).
class _FakeJoinRequests extends JoinRequestService {
  _FakeJoinRequests()
      : super(sync: SyncService(AuthService()), auth: AuthService());

  List<JoinRequest> _seeded = [];
  final List<String> approved = [];
  final List<String> approvedRoles = [];
  final List<String> denied = [];

  void setSeeded(List<JoinRequest> reqs) {
    _seeded = List.of(reqs);
    notifyListeners();
  }

  @override
  List<JoinRequest> get allPendingRequests => List.unmodifiable(_seeded);

  @override
  void watchAdminCircles(
    List<CircleInfo> adminCircles, {
    String? pinHash,
  }) {
    // No-op in tests: the seeded list IS the watched data.
  }

  @override
  Future<bool> approve(
    String circleId,
    String uid, {
    String role = 'child',
  }) async {
    approved.add('$circleId:$uid');
    approvedRoles.add('$circleId:$uid:$role');
    _seeded.removeWhere((r) => r.circleId == circleId && r.uid == uid);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> deny(
    String circleId,
    String uid, {
    String reason = JoinDenyReason.parentDenied,
  }) async {
    denied.add('$circleId:$uid');
    _seeded.removeWhere((r) => r.circleId == circleId && r.uid == uid);
    notifyListeners();
    return true;
  }
}
