import 'package:apnacircle/core/app_lock_service.dart';
import 'package:apnacircle/core/time_lock.dart';
import 'package:flutter_test/flutter_test.dart';

/// App Lock — unlocked by default (v0.6.33).
///
/// User order 29 Nov 2026: apps must be UNLOCKED by default — the
/// parent locks only the ones they choose. Before this, every
/// preset was created locked=true and a stored all-locked list was
/// read back as locked, so the Locks screen showed all 8 presets
/// switched ON for a fresh child.
void main() {
  group('v0.6.33 — unlocked by default', () {
    test('(a) all 8 presets are unlocked by default', () {
      expect(AppLockService.presets, hasLength(8));
      expect(
        AppLockService.presets.every((a) => !a.locked),
        isTrue,
      );
      // PUBG keeps its time mode + workday window — only the
      // locked flag changed.
      final pubg =
          AppLockService.presets.firstWhere((a) => a.name == 'PUBG');
      expect(pubg.mode, LockMode.time);
      expect(pubg.window, TimeWindow.workday8to2);
      expect(pubg.locked, isFalse);
    });

    test('(b) legacy all-locked 8-preset list migrates to unlocked', () {
      final legacyJson = <String, dynamic>{
        'apps': AppLockService.presets
            .map((a) => a.copyWith(locked: true).toJson())
            .toList(),
        'locationLocked': true,
        'internetAlert': true,
      };
      final settings = LockSettings.fromJson(legacyJson);
      expect(settings.apps, hasLength(8));
      expect(settings.apps.every((a) => !a.locked), isTrue);
      expect(settings.wasMigrated, isTrue);
      // The migration never writes itself back.
      expect(settings.toJson().containsKey('wasMigrated'), isFalse);
      // PUBG keeps its time mode + window after migration (the
      // window round-trips through JSON, so compare fields —
      // TimeWindow has no ==, identity would fail).
      final pubg = settings.apps.firstWhere((a) => a.name == 'PUBG');
      expect(pubg.mode, LockMode.time);
      expect(pubg.window?.startMinutes, 480);
      expect(pubg.window?.endMinutes, 840);
      expect(pubg.window?.days, {1, 2, 3, 4, 5});
      // The two switches are untouched by the migration.
      expect(settings.locationLocked, isTrue);
      expect(settings.internetAlert, isTrue);
    });

    test('(c) one deliberately locked app is NOT migrated', () {
      final json = <String, dynamic>{
        'apps': AppLockService.presets
            .map((a) => a.copyWith(locked: a.name == 'YouTube').toJson())
            .toList(),
      };
      final settings = LockSettings.fromJson(json);
      expect(settings.wasMigrated, isFalse);
      final youtube =
          settings.apps.firstWhere((a) => a.name == 'YouTube');
      expect(youtube.locked, isTrue);
      expect(
        settings.apps.where((a) => a.name != 'YouTube').every((a) => !a.locked),
        isTrue,
      );
    });

    test('(d) a locked custom app is NOT migrated', () {
      final json = <String, dynamic>{
        'apps': [
          ...AppLockService.presets.map((a) => a.toJson()),
          AppLockService.customApp('Snapchat').toJson(),
        ],
      };
      final settings = LockSettings.fromJson(json);
      expect(settings.wasMigrated, isFalse);
      final snapchat =
          settings.apps.firstWhere((a) => a.name == 'Snapchat');
      expect(snapchat.locked, isTrue);
      expect(snapchat.isCustom, isTrue);
      expect(settings.apps.every((a) => a.name == 'Snapchat' || !a.locked),
          isTrue);
    });

    test('(e) customApp() returns locked=true (Add & Lock)', () {
      final app = AppLockService.customApp('Snapchat');
      expect(app.locked, isTrue);
      expect(app.isCustom, isTrue);
      expect(app.packageName, 'custom:snapchat');
    });

    test('fromJson without a locked key defaults to unlocked', () {
      const app = LockedApp(name: 'YouTube', packageName: 'com.google.android.youtube');
      expect(app.locked, isFalse);
      final back = LockedApp.fromJson({
        'name': 'YouTube',
        'package': 'com.google.android.youtube',
      });
      expect(back.locked, isFalse);
    });

    test('a single deliberately locked app list is NOT migrated', () {
      final settings = LockSettings.fromJson({
        'apps': [
          {
            'name': 'YouTube',
            'package': 'com.google.android.youtube',
            'locked': true,
          },
        ],
      });
      expect(settings.wasMigrated, isFalse);
      expect(settings.apps.single.locked, isTrue);
    });

    test('locationLocked / internetAlert defaults stay true', () {
      const settings = LockSettings();
      expect(settings.locationLocked, isTrue);
      expect(settings.internetAlert, isTrue);
      final fromOldNode = LockSettings.fromJson({
        'apps': [
          {'name': 'YouTube', 'package': 'com.google.android.youtube'},
        ],
      });
      expect(fromOldNode.locationLocked, isTrue);
      expect(fromOldNode.internetAlert, isTrue);
    });
  });
}
