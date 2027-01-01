import 'package:apnacircle/core/app_lock_service.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// v0.6.35 (part 2) — members are NEVER app-lock targets.
///
/// Design decided by the user 29 Nov 2026: a parent can never lock
/// a member's (or elderly's) apps, and a member's own phone never
/// enforces a lock list. Only a 'child' is a lock target, exactly
/// as in v0.6.33/v0.6.34. Circle creation has no role gate and is
/// untouched by this change.
///
/// Pre-change behaviour (verified in code before the fix):
/// * Locks screen target list was `!m.isParent` — members AND
///   elderly appeared in the dropdown and could be picked.
/// * `publishLocks` wrote any memberId's locks node, no role check.
/// * Enforcement (`mayApplyLocally`, the Locks-screen subscription
///   and Home's lock subscription) treated every non-admin the
///   same — a member's phone WOULD have enforced the list.
void main() {
  /// The v0.6.35 target predicate, as used by the Locks screen
  /// (default target + dropdown): ONLY children.
  List<Member> lockTargets(List<Member> members, String selfUid) =>
      members
          .where((m) => m.role == 'child' && m.id != selfUid)
          .toList();

  group('v0.6.35 — member is not a lock target', () {
    final members = [
      const Member(id: 'p1', name: 'Dad', phone: '', role: 'parent'),
      const Member(id: 'c1', name: 'Iza', phone: '', role: 'child'),
      const Member(id: 'e1', name: 'Dadi', phone: '', role: 'elderly'),
      const Member(id: 'm1', name: 'Ali', phone: '', role: 'member'),
      const Member(id: 'm2', name: 'Sidra', phone: '', role: 'member'),
    ];

    test('only the child appears in the lock-target list', () {
      final targets = lockTargets(members, 'p1');
      expect(targets.map((m) => m.id).toList(), ['c1']);
    });

    test('a member is never a target, even as the only non-parent',
        () {
      final onlyMember = [
        const Member(id: 'p1', name: 'Dad', phone: '', role: 'parent'),
        const Member(id: 'm1', name: 'Ali', phone: '', role: 'member'),
      ];
      expect(lockTargets(onlyMember, 'p1'), isEmpty);
    });

    test('an elderly member is never a target', () {
      final onlyElderly = [
        const Member(id: 'p1', name: 'Dad', phone: '', role: 'parent'),
        const Member(id: 'e1', name: 'Dadi', phone: '', role: 'elderly'),
      ];
      expect(lockTargets(onlyElderly, 'p1'), isEmpty);
    });

    test('the old non-parent filter WOULD have offered member + '
        'elderly (documents the hole this fixes)', () {
      final oldTargets = members
          .where((m) => !m.isParent && m.id != 'p1')
          .map((m) => m.id)
          .toList();
      expect(oldTargets, ['c1', 'e1', 'm1', 'm2']);
    });

    test('isLockableRole: only child', () {
      expect(AppLockService.isLockableRole('child'), isTrue);
      expect(AppLockService.isLockableRole('member'), isFalse);
      expect(AppLockService.isLockableRole('elderly'), isFalse);
      expect(AppLockService.isLockableRole('parent'), isFalse);
      expect(AppLockService.isLockableRole(null), isFalse);
      expect(AppLockService.isLockableRole(''), isFalse);
    });
  });

  group('v0.6.35 — publishLocks refuses a member target', () {
    // publishLocks itself needs a live Firebase session, so the
    // role gate it calls FIRST is pinned here as a pure function:
    // a member/elderly/parent/unknown target is refused before
    // any write is attempted.
    test('canPublishLocksForRole: child only', () {
      expect(canPublishLocksForRole('child'), isTrue);
      expect(canPublishLocksForRole('member'), isFalse);
      expect(canPublishLocksForRole('elderly'), isFalse);
      expect(canPublishLocksForRole('parent'), isFalse);
      expect(canPublishLocksForRole(null), isFalse);
    });
  });

  group('v0.6.35 — member-side enforcement does not apply locks', () {
    const channel = MethodChannel('com.gigblow.circle/applock');
    final calls = <MethodCall>[];

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    const lockedApps = [
      LockedApp(
        name: 'YouTube',
        packageName: 'com.google.android.youtube',
        locked: true,
      ),
    ];

    test('member role: no channel call, returns false', () async {
      final ok =
          await AppLockService.applyLocksForRole(lockedApps, role: 'member');
      expect(ok, isFalse);
      expect(calls, isEmpty);
    });

    test('elderly role: no channel call, returns false', () async {
      final ok =
          await AppLockService.applyLocksForRole(lockedApps, role: 'elderly');
      expect(ok, isFalse);
      expect(calls, isEmpty);
    });

    test('parent role: no channel call, returns false', () async {
      final ok =
          await AppLockService.applyLocksForRole(lockedApps, role: 'parent');
      expect(ok, isFalse);
      expect(calls, isEmpty);
    });

    test('unknown (null) role: no channel call, returns false', () async {
      final ok =
          await AppLockService.applyLocksForRole(lockedApps, role: null);
      expect(ok, isFalse);
      expect(calls, isEmpty);
    });

    test('child role: list IS applied (one channel call)', () async {
      final ok =
          await AppLockService.applyLocksForRole(lockedApps, role: 'child');
      expect(ok, isTrue);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'applyLocks');
      expect(
        (calls.single.arguments as Map)['packages'],
        ['com.google.android.youtube'],
      );
    });
  });

  group('v0.6.35 — child behaviour unchanged', () {
    test('mayApplyLocally: child phone still applies its own locks',
        () {
      expect(
        AppLockService.mayApplyLocally(isAdmin: false, role: 'child'),
        isTrue,
      );
    });

    test('mayApplyLocally: member/elderly phone never applies locally',
        () {
      expect(
        AppLockService.mayApplyLocally(isAdmin: false, role: 'member'),
        isFalse,
      );
      expect(
        AppLockService.mayApplyLocally(isAdmin: false, role: 'elderly'),
        isFalse,
      );
    });

    test('mayApplyLocally: parent never applies locally, role or not',
        () {
      expect(
        AppLockService.mayApplyLocally(isAdmin: true, role: 'child'),
        isFalse,
      );
      expect(AppLockService.mayApplyLocally(isAdmin: true), isFalse);
    });

    test('mayApplyLocally: unknown admin status still fails closed',
        () {
      expect(AppLockService.mayApplyLocally(isAdmin: null), isFalse);
      expect(
        AppLockService.mayApplyLocally(isAdmin: null, role: 'child'),
        isFalse,
      );
    });

    test('mayApplyLocally without a role keeps the old contract', () {
      // Existing callers that pass no role see no change.
      expect(AppLockService.mayApplyLocally(isAdmin: false), isTrue);
      expect(AppLockService.mayApplyLocally(isAdmin: true), isFalse);
      expect(AppLockService.mayApplyLocally(isAdmin: null), isFalse);
    });

    test('child lock list still computes blocked packages as before',
        () {
      const apps = [
        LockedApp(
          name: 'YouTube',
          packageName: 'com.google.android.youtube',
          locked: true,
        ),
        LockedApp(
          name: 'Chrome',
          packageName: 'com.android.chrome',
          locked: false,
        ),
      ];
      expect(
        AppLockService.lockedPackagesNow(
            apps, DateTime(2026, 11, 23, 10, 0)),
        ['com.google.android.youtube'],
      );
    });
  });

  group('v0.6.35 — Home lock subscription never enforces for '
      'member/elderly/parent', () {
    // _ensureLockSubscription (home_map_screen.dart) is a widget
    // method that reads a live SyncService, so it has no unit test
    // here. What IS pinned: the exact gate it checks before
    // subscribing — non-admin AND a lockable role — built from
    // the same helpers the method calls, plus the defence in
    // depth at the apply sites (a role flip after subscribing
    // still cannot enforce, because every apply routes through
    // applyLocksForRole with the CURRENT role).
    //
    // Widget-level gap (honest): no test here mounts Home and
    // proves the subscription is skipped for a member — that
    // needs a mocked SyncService + Firebase, and a live phone to
    // prove end to end. The pure gate + apply behaviour below is
    // the closest pin short of that.
    bool homeSubscribes({required bool? isAdmin, required String? role}) =>
        isAdmin == false && AppLockService.isLockableRole(role);

    test('child phone subscribes', () {
      expect(homeSubscribes(isAdmin: false, role: 'child'), isTrue);
    });

    test('member phone never subscribes', () {
      expect(homeSubscribes(isAdmin: false, role: 'member'), isFalse);
    });

    test('elderly phone never subscribes', () {
      expect(homeSubscribes(isAdmin: false, role: 'elderly'), isFalse);
    });

    test('parent phone never subscribes (admin branch wipes instead)',
        () {
      expect(homeSubscribes(isAdmin: true, role: 'parent'), isFalse);
    });

    test('unknown admin status never subscribes (fail closed)', () {
      expect(homeSubscribes(isAdmin: null, role: 'child'), isFalse);
    });

    test('unknown role never subscribes (fail closed)', () {
      expect(homeSubscribes(isAdmin: false, role: null), isFalse);
    });
  });

  group('v0.6.35 — Home apply sites ignore a role flip to member', () {
    const channel = MethodChannel('com.gigblow.circle/applock');
    final calls = <MethodCall>[];

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    const lockedApps = [
      LockedApp(
        name: 'YouTube',
        packageName: 'com.google.android.youtube',
        locked: true,
      ),
    ];

    test('subscribed as a child, then role flips to member: later '
        'events apply nothing', () async {
      // First event, still a child: enforced.
      var ok =
          await AppLockService.applyLocksForRole(lockedApps, role: 'child');
      expect(ok, isTrue);
      expect(calls, hasLength(1));
      // Role flipped to member (circle role changed / member
      // moved circles): the next event must not touch native.
      ok =
          await AppLockService.applyLocksForRole(lockedApps, role: 'member');
      expect(ok, isFalse);
      expect(calls, hasLength(1));
    });

    test('elderly role at the apply site: no channel call', () async {
      final ok =
          await AppLockService.applyLocksForRole(lockedApps, role: 'elderly');
      expect(ok, isFalse);
      expect(calls, isEmpty);
    });
  });
}
