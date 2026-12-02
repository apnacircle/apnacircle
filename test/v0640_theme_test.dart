import 'package:apnacircle/core/app_colors.dart';
import 'package:apnacircle/core/avatar_letter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('v0.6.40 Bold Sunset — avatar colours', () {
    test('avatarColorFor is deterministic per key', () {
      expect(avatarColorFor('uid-123'), avatarColorFor('uid-123'));
      expect(avatarColorFor(''), avatarColorFor(''));
    });

    test('avatarColorFor only uses the sunset palette', () {
      for (final key in ['a', 'Mujahid', 'uid-1', 'uid-2', 'xyz', '']) {
        expect(AppColors.avatarPalette, contains(avatarColorFor(key)));
      }
    });

    test('different members get different colours', () {
      final colours = {
        for (final name in ['Mujahid', 'Ali', 'Ammi', 'Iza', 'Imran',
          'Mehvish', 'Sidra', 'Hamna'])
          avatarColorFor(name),
      };
      expect(colours.length, greaterThanOrEqualTo(3));
    });

    test('avatarLetter still safe on empty names', () {
      expect(avatarLetter(''), '?');
      expect(avatarLetter('Ali'), 'A');
    });
  });

  group('v0.6.40 Bold Sunset — palette', () {
    test('sunset gradient is purple -> pink -> orange', () {
      expect(AppColors.sunsetGradient.colors, [
        AppColors.purple,
        AppColors.pink,
        AppColors.orange,
      ]);
    });

    test('each bottom tab has its own section colour', () {
      expect(AppColors.tabColor(0), AppColors.pink); // Chat
      expect(AppColors.tabColor(1), AppColors.purple); // Map
      expect(AppColors.tabColor(2), AppColors.orange); // Alerts
      expect(AppColors.tabColor(3), AppColors.violet); // Locks
      expect(AppColors.tabColor(4), AppColors.amber); // Plan
      expect(AppColors.tabColor(5), AppColors.plum); // Settings
    });

    test('tier colours: Silver violet, Gold amber, Platinum purple', () {
      expect(AppColors.tierColor('silver'), AppColors.violet);
      expect(AppColors.tierColor('gold'), AppColors.amber);
      expect(AppColors.tierColor('platinum'), AppColors.purple);
    });

    test('safe green is only the semantic green', () {
      expect(AppColors.safeGreen, const Color(0xFF16A34A));
    });
  });
}
