import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/escape_gate.dart';
import '../core/language_service.dart';
import '../l10n/strings.dart';
import '../services/pin_service.dart';
import '../services/sync_service.dart';

/// Shows a PIN prompt and runs [onUnlocked] only when the PIN is
/// correct. Used by EVERY locked change: alert toggles, locks,
/// location sharing, plan changes.
///
/// [expectedHash]: when given, the entered PIN is verified against
/// THIS hash (SHA-256 of "apnacircle:<pin>") instead of the PIN
/// stored on this phone. That is how a child's phone verifies the
/// parent's code for the escape hatches (v0.6.13, part E): the
/// child's phone has no local PIN, so it verifies against the
/// circle's stored parent PIN hash.
///
/// [titleKey] / [wrongPinKey]: callers that gate a specific
/// setting (v0.6.38: office hours) pass their own title + error so
/// the user sees WHAT the PIN is for and what did not happen on a
/// wrong PIN. Defaults keep the generic prompt for every existing
/// caller.
Future<void> askParentPin(
  BuildContext context, {
  required VoidCallback onUnlocked,
  String? expectedHash,
  String titleKey = 'scr_pinGateTitle',
  String wrongPinKey = 'pinWrong',
}) async {
  final isUrdu = context.read<LanguageService>().isUrdu;
  String t(String key) => tr(isUrdu, key);
  final pinCtrl = TextEditingController();
  String? error;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: Text(t(titleKey)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: pinCtrl,
              keyboardType: TextInputType.number,
              obscureText: true,
              maxLength: 6,
              autofocus: true,
              decoration: InputDecoration(
                labelText: t('scr_pinGateEnter'),
                border: const OutlineInputBorder(),
              ),
            ),
            if (error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(error!, style: const TextStyle(color: Colors.red)),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('cancel')),
          ),
          FilledButton(
            onPressed: () {
              final correct = expectedHash != null
                  ? verifyPinAgainstHash(pinCtrl.text, expectedHash)
                  : context.read<PinService>().verify(pinCtrl.text);
              if (correct) {
                Navigator.pop(ctx, true);
              } else {
                setState(() => error = t(wrongPinKey));
              }
            },
            child: Text(t('scr_pinGateUnlock')),
          ),
        ],
      ),
    ),
  );
  if (ok == true) onUnlocked();
}

/// Ask for the parent PIN before removing uninstall protection
/// (v0.6.13, both directions of the user's order).
///
/// The gate is the PARENT CODE, not the role: the parent holding
/// the child's phone enters HIS code (verified against the
/// circle's stored parent PIN hash when this phone has no local
/// PIN), and the parent on their own phone enters the same code
/// (verified against the local hash). A child without the code
/// can never get through. When NO parent PIN hash can be found at
/// all (never set, or offline with nothing stored), the removal
/// is BLOCKED — fail closed — with a plain message, never let
/// through unverified.
Future<void> askParentPinForProtectionRemoval(
  BuildContext context, {
  required SyncService sync,
  required PinService pin,
  required VoidCallback onUnlocked,
}) async {
  final isUrdu = context.read<LanguageService>().isUrdu;
  String t(String key) => tr(isUrdu, key);
  final hash = await resolveParentPinHash(sync: sync, pin: pin);
  if (!context.mounted) return;
  if (hash == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(t('scr_pinGateNotFound')),
      ),
    );
    return;
  }
  await askParentPin(context, expectedHash: hash, onUnlocked: onUnlocked);
}

/// Ask for the parent PIN before opening the activation-code
/// section (v0.6.39, user order 30 Nov 2026: the owner generates
/// codes for plans he sells — only the parent may do it).
///
/// Same resolve + fail-closed shape as the office-hours gate:
/// the PIN stored on THIS phone first (the owner's phone has it),
/// otherwise the circle's stored parent PIN hash from the server.
/// When NO hash can be found at all, the section stays closed —
/// blocked with a plain message, never let through unverified.
/// A wrong PIN shows the codes-specific error inside the prompt.
Future<void> askParentPinForCodes(
  BuildContext context, {
  required SyncService sync,
  required PinService pin,
  required VoidCallback onUnlocked,
}) async {
  final isUrdu = context.read<LanguageService>().isUrdu;
  String t(String key) => tr(isUrdu, key);
  final hash = await resolveParentPinHash(sync: sync, pin: pin);
  if (!context.mounted) return;
  if (hash == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(t('scr_pinGateNotFound')),
      ),
    );
    return;
  }
  await askParentPin(
    context,
    expectedHash: hash,
    titleKey: 'code_pinTitle',
    wrongPinKey: 'code_pinWrong',
    onUnlocked: onUnlocked,
  );
}

/// Ask for the parent PIN before setting or changing the office
/// hours (v0.6.38, user order 30 Nov 2026: "jab bhi time set
/// karna ho to password / PIN se set ho").
///
/// Same resolve + fail-closed shape as the protection-removal
/// gate: the PIN stored on THIS phone first (the head's phone
/// has it), otherwise the circle's stored parent PIN hash from
/// the server. When NO hash can be found at all, the hours are
/// NOT set or changed — blocked with a plain message, never let
/// through unverified. A wrong PIN shows the office-specific
/// error inside the prompt and the hours stay exactly as they
/// were; cancelling changes nothing. Consent Accept/Decline and
/// withdrawal are NOT gated — only the head setting or changing
/// the hours is.
Future<void> askParentPinForOfficeHours(
  BuildContext context, {
  required SyncService sync,
  required PinService pin,
  required VoidCallback onUnlocked,
}) async {
  final isUrdu = context.read<LanguageService>().isUrdu;
  String t(String key) => tr(isUrdu, key);
  final hash = await resolveParentPinHash(sync: sync, pin: pin);
  if (!context.mounted) return;
  if (hash == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(t('scr_pinGateNotFound')),
      ),
    );
    return;
  }
  await askParentPin(
    context,
    expectedHash: hash,
    titleKey: 'office_pinTitle',
    wrongPinKey: 'office_pinWrong',
    onUnlocked: onUnlocked,
  );
}
