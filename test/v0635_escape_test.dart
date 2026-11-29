import 'package:apnacircle/core/escape_gate.dart';
import 'package:apnacircle/services/pin_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Escape gate, v0.6.35 correction (user order 29 Nov 2026):
/// a MEMBER must not be able to delete the app or leave the circle
/// without the admin's permission. The gate covers BOTH child and
/// member; 'elderly' stays ungated. There is no separate
/// leave-circle action in the app — leaving happens via sign out
/// or delete account, and both call sites (CircleScreen
/// _passEscapeGate and Settings delete-account) use this one
/// predicate, so gating the predicate gates all three escapes.
void main() {
  group('escape gate v0.6.35 — member needs the admin PIN too', () {
    test('member sign-out requires the parent PIN', () {
      expect(childEscapeNeedsParentPin('member'), true);
    });

    test('member delete-account requires the parent PIN', () {
      // Same predicate as sign-out: both escapes share the gate.
      expect(childEscapeNeedsParentPin('member'), true);
    });

    test('member leaving the circle requires the parent PIN', () {
      // Leaving = sign out or delete account; no separate action.
      expect(childEscapeNeedsParentPin('member'), true);
    });

    test('child still gated', () {
      expect(childEscapeNeedsParentPin('child'), true);
    });

    test('elderly still ungated', () {
      expect(childEscapeNeedsParentPin('elderly'), false);
    });

    test('parent never gated', () {
      expect(childEscapeNeedsParentPin('parent'), false);
    });

    test('demo mode (no role) never gated', () {
      expect(childEscapeNeedsParentPin(null), false);
    });

    test('unknown role never gated (same as before)', () {
      expect(childEscapeNeedsParentPin('stranger'), false);
    });

    test('member escape: correct parent PIN verifies, wrong PIN fails',
        () {
      const pin = '4821';
      final hash = PinService.hashPin(pin);
      expect(verifyPinAgainstHash(pin, hash), true);
      expect(verifyPinAgainstHash('0000', hash), false);
    });
  });
}
