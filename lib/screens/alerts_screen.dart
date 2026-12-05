import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/alerts.dart';
import '../core/app_colors.dart';
import '../core/language_service.dart';
import '../l10n/strings.dart';
import '../services/family_service.dart';
import '../services/notification_service.dart';
import '../widgets/sos_buttons.dart';
import 'pin_gate_dialog.dart';

/// All 15 alerts, each with its OWN on/off switch.
/// Who may change them (v0.6.35):
/// * A MEMBER controls their OWN alerts — no parent PIN, the
///   switch takes effect immediately and syncs.
/// * A CHILD cannot change the other alerts from their own phone
///   — the parent PIN is still required (the parent enters it on
///   the child's phone). The parent cannot change a member's
///   alerts for them: the UI never offers it, and
///   FamilyService.setAlert refuses any such write.
/// * "SOS by SMS" (v0.6.21) needs no PIN for anyone, so a child
///   in trouble is never locked out of an emergency alert.
class AlertsScreen extends StatelessWidget {
  const AlertsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final lang = context.watch<LanguageService>();
    final isUrdu = lang.isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final family = context.watch<FamilyService>();
    // v0.6.41: watch the bell state — while it rings, the stop
    // banner below shows; it hides the moment the bell stops
    // (NotificationService notifies on the ringing change).
    final notifications = context.watch<NotificationService>();
    // v0.6.34 QA: this used to read `family.me` — the FIRST
    // member in list order — which in synced mode is whoever's
    // uid sorts first, NOT me. The screen then showed (and the
    // switches changed) ANOTHER member's alerts. `myMember` is
    // looked up by my uid; null (synced, my node not loaded yet)
    // shows the empty state instead of someone else's switches.
    final member = family.myMember;
    if (member == null) {
      return Center(child: Text(t('scr_alertsNoMembers')));
    }
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // v0.6.41: while the alert bell is ringing, a stop banner
        // — one tap silences it (same action as the SOS SnackBar
        // on Home). Hidden the moment the bell stops.
        if (notifications.isAlertBellRinging) ...[
          Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.red.shade50,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.red.shade200),
            ),
            child: Row(
              children: [
                const Icon(Icons.notifications_active, color: Colors.red),
                const SizedBox(width: 8),
                Expanded(child: Text(t('scr_alertsBellRinging'))),
                TextButton(
                  onPressed: () {
                    unawaited(notifications.stopAlertBell());
                  },
                  child: Text(t('scr_homeStopBell')),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        // v0.6.42: the SOS buttons moved here from the Map tab —
        // the user said the SOS button belongs in Alerts, not on
        // the Map. Big red SOS + orange SMS SOS below it (only
        // when the SOS-by-SMS alert is ON). Below the stop-bell
        // banner above, so a ringing bell's stop control is
        // still seen first.
        const SosButtons(),
        const SizedBox(height: 16),
        // v0.6.40: section accent — orange bell + title.
        Row(
          children: [
            const Icon(Icons.notifications, color: AppColors.orange),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                tf('scr_alertsFor', {
                  'name': member.name,
                  'count': AlertType.values.length,
                }),
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // v0.6.35: a member sees their own intro — no PIN needed
        // for their own alerts. Everyone else sees the PIN rule.
        Text(
          member.role == 'member'
              ? t('alert_member_intro')
              : t('scr_alertsIntro'),
        ),
        const SizedBox(height: 16),
        for (final type in AlertType.values)
          SwitchListTile(
            title: Text(type.label(isUrdu: isUrdu)),
            subtitle: type.hint(isUrdu: isUrdu) == null
                ? null
                : Text(type.hint(isUrdu: isUrdu)!),
            // v0.6.34 QA: a missing key is the DEFAULT, not OFF
            // — a fresh member's alerts map is empty, and the
            // safety alerts default ON. Showing OFF (and then
            // publishing that OFF on the next toggle) lied about
            // the real state.
            value: member.alerts[type] ??
                defaultAlertSettings()[type] ??
                false,
            onChanged: (value) {
              // v0.6.21: SOS by SMS is independent — no PIN, so
              // any member can activate it in an emergency.
              // v0.6.35: a member controls their OWN alerts —
              // no PIN for any switch. A child still needs the
              // parent PIN for every other alert.
              if (member.role == 'member' || !type.needsParentPin) {
                family.setAlert(member.id, type, value);
                return;
              }
              askParentPin(
                context,
                onUnlocked: () => family.setAlert(member.id, type, value),
              );
            },
          ),
      ],
    );
  }
}
