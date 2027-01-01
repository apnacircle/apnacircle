import 'package:apnacircle/core/app_lock_service.dart';
import 'package:apnacircle/core/time_lock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// App Lock enforcement, v0.6.34 (fault #5: locked apps still open).
///
/// Two real bugs found while investigating the enforcement path:
///
/// 1. NATIVE/DART PARITY (AppLockService.kt): a time-mode rule with
///    NO window was blocked 24/7 natively (start=0 / end=0 reads as
///    an overnight window, and mins >= 0 is always true) while Dart
///    treats it as NEVER locked (window?.isActiveAt(now) ?? false).
///    Same for a window with an EMPTY days list: Dart never
///    activates it, native defaulted empty days to all 7 days.
///    These tests pin the DART side of that contract — the native
///    fix mirrors it (Rule.hasWindow + days kept empty when the
///    key is present-but-empty). Native enforcement itself cannot
///    be tested in this suite (no AccessibilityService in tests).
/// 2. applyLocks ESCAPED MissingPluginException: it does NOT extend
///    PlatformException, so a channel with no native handler threw
///    an uncaught async error out of every fire-and-forget caller
///    (Home's lock subscription, the Locks screen) and the apply
///    silently never happened. applyLocks / isServiceEnabled must
///    return false, never throw.
void main() {
  group('v0.6.34 — time-mode without a window is NEVER locked (Dart)', () {
    // 23 Nov 2026 is a Monday.
    test('time-mode app with null window is open at any time', () {
      const app = LockedApp(
        name: 'PUBG',
        packageName: 'com.tencent.ig',
        locked: true,
        mode: LockMode.time,
        window: null,
      );
      expect(app.isLockedAt(DateTime(2026, 11, 23, 10, 0)), isFalse);
      expect(app.isLockedAt(DateTime(2026, 11, 23, 23, 30)), isFalse);
      expect(app.isLockedAt(DateTime(2026, 11, 24, 3, 0)), isFalse);
    });

    test('time-mode app with an empty-days window is never locked', () {
      const app = LockedApp(
        name: 'PUBG',
        packageName: 'com.tencent.ig',
        locked: true,
        mode: LockMode.time,
        window: TimeWindow(
          startMinutes: 8 * 60,
          endMinutes: 14 * 60,
          days: {},
        ),
      );
      expect(app.isLockedAt(DateTime(2026, 11, 23, 10, 0)), isFalse);
    });

    test('fromJson with mode=time and no window keeps window null', () {
      final back = LockedApp.fromJson({
        'name': 'PUBG',
        'package': 'com.tencent.ig',
        'custom': false,
        'locked': true,
        'mode': 'time',
        'window': null,
      });
      expect(back.mode, LockMode.time);
      expect(back.window, isNull);
      expect(back.isLockedAt(DateTime(2026, 11, 23, 10, 0)), isFalse);
    });

    test('lockedPackagesNow excludes a window-less time-mode app', () {
      final apps = [
        const LockedApp(
          name: 'YouTube',
          packageName: 'com.google.android.youtube',
          locked: true,
        ),
        const LockedApp(
          name: 'PUBG',
          packageName: 'com.tencent.ig',
          locked: true,
          mode: LockMode.time,
          window: null,
        ),
      ];
      expect(
        AppLockService.lockedPackagesNow(apps, DateTime(2026, 11, 23, 10, 0)),
        ['com.google.android.youtube'],
      );
    });
  });

  group('v0.6.34 — applyLocks payload for a window-less time-mode app', () {
    const channel = MethodChannel('com.gigblow.circle/applock');
    final calls = <MethodCall>[];

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      calls.clear();
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('schedule carries mode=time with window null (native: inactive)',
        () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      const apps = [
        LockedApp(
          name: 'PUBG',
          packageName: 'com.tencent.ig',
          locked: true,
          mode: LockMode.time,
          window: null,
        ),
      ];
      final ok = await AppLockService.applyLocks(apps);
      expect(ok, isTrue);
      expect(calls, hasLength(1));
      final args = calls.single.arguments as Map;
      // The app is NOT in the currently-blocked packages — Dart
      // says it is open right now.
      expect((args['packages'] as List), isEmpty);
      final schedule = args['schedule'] as List;
      expect(schedule, hasLength(1));
      expect((schedule[0] as Map)['mode'], 'time');
      expect((schedule[0] as Map)['window'], isNull);
    });

    test('applyLocks returns false, never throws, without a handler',
        () async {
      // No mock handler at all: the framework throws
      // MissingPluginException, which is NOT a PlatformException.
      final ok = await AppLockService.applyLocks(
        const [LockedApp(name: 'X', packageName: 'com.x')],
      );
      expect(ok, isFalse);
    });

    test('applyLocks returns false when the handler throws '
        'MissingPluginException', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw MissingPluginException();
      });
      final ok = await AppLockService.applyLocks(
        const [LockedApp(name: 'X', packageName: 'com.x')],
      );
      expect(ok, isFalse);
    });

    test('isServiceEnabled returns false, never throws, without a handler',
        () async {
      expect(await AppLockService.isServiceEnabled(), isFalse);
    });
  });

  group('v0.6.34 — legacy migration is marker-gated (fault #5 hole)', () {
    /// All 8 presets locked. [stamped] adds the v0.6.34 'v' marker
    /// a v0.6.34 publish would write; without it the node is a
    /// legacy pre-v0.6.34 node.
    Map<String, dynamic> allLockedJson({required bool stamped}) {
      final json = <String, dynamic>{
        'apps': AppLockService.presets
            .map((a) => a.copyWith(locked: true).toJson())
            .toList(),
        'locationLocked': true,
        'internetAlert': true,
      };
      if (stamped) json['v'] = LockSettings.schemaVersion;
      return json;
    }

    test('(a) legacy all-8-locked WITHOUT the marker migrates to '
        'unlocked', () {
      final settings = LockSettings.fromJson(allLockedJson(stamped: false));
      expect(settings.apps, hasLength(8));
      expect(settings.apps.every((a) => !a.locked), isTrue);
      expect(settings.wasMigrated, isTrue);
    });

    test('(b) the SAME all-8-locked list WITH the marker stays locked', () {
      final settings = LockSettings.fromJson(allLockedJson(stamped: true));
      expect(settings.apps, hasLength(8));
      expect(settings.apps.every((a) => a.locked), isTrue);
      expect(settings.wasMigrated, isFalse);
      // The child's enforcement list must actually contain all 8.
      expect(
        AppLockService.lockedPackagesNow(
            settings.apps, DateTime(2026, 11, 23, 10, 0)),
        hasLength(8),
      );
    });

    test('(c) toJson stamps the version marker, never wasMigrated', () {
      const settings = LockSettings(
        apps: [
          LockedApp(
            name: 'YouTube',
            packageName: 'com.google.android.youtube',
            locked: true,
          ),
        ],
      );
      final json = settings.toJson();
      expect(json['v'], LockSettings.schemaVersion);
      expect(json['v'], 634);
      expect(json.containsKey('wasMigrated'), isFalse);
    });

    test('(d) round-trip of a stamped unlocked list stays unlocked', () {
      const settings = LockSettings(apps: AppLockService.presets);
      final back = LockSettings.fromJson(settings.toJson());
      expect(back.apps, hasLength(8));
      expect(back.apps.every((a) => !a.locked), isTrue);
      expect(back.wasMigrated, isFalse);
      expect(back.toJson()['v'], 634);
    });

    test('round-trip of a stamped all-8-locked list stays locked', () {
      final settings = LockSettings(
        apps:
            AppLockService.presets.map((a) => a.copyWith(locked: true)).toList(),
      );
      final back = LockSettings.fromJson(settings.toJson());
      expect(back.apps.every((a) => a.locked), isTrue);
      expect(back.wasMigrated, isFalse);
    });
  });
}
