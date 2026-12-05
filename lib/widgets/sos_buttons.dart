import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/alerts.dart';
import '../core/language_service.dart';
import '../l10n/strings.dart';
import '../models/circle.dart';
import '../services/family_service.dart';
import '../services/office_hours_service.dart';
import '../services/sos_sms_service.dart';
import '../services/sync_service.dart';

/// SOS buttons (v0.6.42) — moved from the Map tab to the Alerts
/// tab: the user said the SOS button belongs in Alerts, not on
/// the Map ("jab wo Alert ka button hai to Alert mein jana
/// chahiye, Map wale mein nahi hona chahiye").
///
/// Big red SOS button + orange SMS SOS below it (only when the
/// "SOS by SMS" alert is ON — same condition as on the Map tab).
/// The behaviour is IDENTICAL to the old Map-tab buttons, only
/// the tab changed: the send logic moved here with them
/// ([_sendAlert] + [_sendSmsSos]), including the office-closed
/// refusal, the RTDB SOS event, the SMS confirm dialog + 60 s
/// throttle + cost note, and the same SnackBar confirmations.
class SosButtons extends StatelessWidget {
  const SosButtons({super.key});

  @override
  Widget build(BuildContext context) {
    final isUrdu = context.watch<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    // Same condition as the old Map tab: the "SOS by SMS" alert
    // ON (default OFF).
    final smsSosOn =
        context.watch<FamilyService>().myMember?.alerts[AlertType.sosSms] ??
            defaultAlertSettings()[AlertType.sosSms] ??
            false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton.icon(
          onPressed: () => _sendSos(context),
          style: FilledButton.styleFrom(
            backgroundColor: Colors.red,
            padding: const EdgeInsets.symmetric(vertical: 16),
          ),
          // v0.6.1: was Icons.sos — that icon IS the letters "SOS",
          // so next to the "SOS" label the button read "SOS SOS".
          // Icons.emergency is a siren glyph, so the label "SOS"
          // now appears exactly once.
          icon: const Icon(Icons.emergency),
          label: Text(
            t('sos'),
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        // v0.6.18: a SEPARATE SMS SOS button — only when the
        // parent turned the "SOS by SMS" alert ON (default OFF).
        // Orange, below the normal SOS button, so the two can
        // never be confused; it asks first (see _sendSmsSos)
        // because every press costs money.
        if (smsSosOn) ...[
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () => _sendSmsSos(context),
            style: FilledButton.styleFrom(
              backgroundColor: Colors.orange,
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
            icon: const Icon(Icons.sms),
            label: const Text(
              'SMS SOS',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _sendSos(BuildContext context) =>
      _sendAlert(context, viaSms: false);

  /// v0.6.18: the SEPARATE SMS SOS button. It asks FIRST, because
  /// it costs money (~Rs. 2 per member SMS, charged to this SIM):
  /// nothing is sent unless the user confirms. Only for a real
  /// emergency — when the net is off or the family's apps are
  /// closed, so the normal SOS cannot reach them.
  Future<void> _sendSmsSos(BuildContext context) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t('scr_homeSendSmsSosTitle')),
        content: Text(t('scr_homeSendSmsSosBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t('scr_homeSendSms')),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await _sendAlert(context, viaSms: true);
  }

  Future<void> _sendAlert(BuildContext context, {required bool viaSms}) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    // v0.6.37: the office circle is closed — no SOS in it until
    // it opens again (the user's words: "Time ke baad koi chat,
    // koi SOS nahi"). Per office circle only; a family circle is
    // never closed. Say so plainly instead of sending nothing
    // and looking broken.
    final office = context.read<OfficeHoursService>();
    if (office.isOffice && !office.isOpen()) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t('office_closedSos'))),
        );
      }
      return;
    }
    final family = context.read<FamilyService>();
    final sync = context.read<SyncService>();
    final sosSms = context.read<SosSmsService>();
    final mine = family.myMember;
    // v0.3: the SOS event goes to the whole circle (RTDB) so the
    // parent's phone gets it live; FCM push for the same event
    // needs a server (see NotificationService — not faked here).
    var rtdbSent = false;
    if (sync.isAvailable && sync.activeCircleId != null && mine != null) {
      await sync.sendEvent(
        sync.activeCircleId!,
        CircleEvent(
          type: 'sos',
          fromUid: mine.id,
          fromName: mine.name,
          at: DateTime.now(),
          lat: mine.lat,
          lon: mine.lon,
        ),
      );
      rtdbSent = true;
    }
    // v0.6.18: SOS by SMS to the whole family — only from the
    // separate SMS SOS button (viaSms), never from the normal SOS
    // button. It works even when the app is closed on their phones
    // (and even when THIS phone has no data), because it needs no
    // server and no internet, only mobile signal. It runs whether
    // or not the RTDB event above went out. Costs the sender
    // ~Rs. 2 per member SMS without a bundle; a successful batch
    // is throttled for 60 s so a double-tap does not charge twice.
    var smsSent = 0;
    var smsNeeded = false;
    var smsDenied = false;
    var smsThrottled = false;
    if (viaSms && mine != null) {
      final result = await sosSms.sendSosSms(
        fromName: mine.name,
        members: family.members,
        senderId: mine.id,
        lat: mine.lat,
        lon: mine.lon,
      );
      smsSent = result.sent;
      smsNeeded = result.recipients > 0;
      smsDenied = result.permissionDenied;
      smsThrottled = result.throttled;
    }
    if (!context.mounted) return;
    final String message;
    if (rtdbSent && smsSent > 0) {
      message = smsSent == 1
          ? t('scr_homeSosSentSmsOne')
          : tf('scr_homeSosSentSmsMany', {'count': smsSent});
    } else if (rtdbSent && smsDenied && smsNeeded) {
      message = t('scr_homeSosSmsBlocked');
    } else if (rtdbSent && smsNeeded && smsSent == 0 && !smsThrottled) {
      // v0.6.34 QA: SMS was needed and nothing went out, but the
      // old code fell through to plain "SOS sent" — the user
      // believed the SMS reached their family when it did not.
      // Say so plainly so they can retry.
      message = t('scr_homeSosSmsFailed');
    } else if (rtdbSent && viaSms && !smsNeeded && !smsThrottled) {
      // v0.6.34 QA: same lie the other way — nobody has a mobile
      // number saved, so no SMS could be sent at all, yet the old
      // "SOS sent" hid it.
      message = t('scr_homeSosNoNumbers');
    } else if (rtdbSent) {
      message = t('sosSent');
    } else if (smsSent > 0) {
      message = smsSent == 1
          ? t('scr_homeSosSentSmsOnlyOne')
          : tf('scr_homeSosSentSmsOnlyMany', {'count': smsSent});
    } else if (smsThrottled) {
      message = t('scr_homeSosThrottled');
    } else if (smsDenied) {
      message = t('scr_homeSosSmsDenied');
    } else {
      message = t('scr_homeSosFailed');
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }
}
