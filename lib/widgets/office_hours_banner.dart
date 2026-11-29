import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/language_service.dart';
import '../core/office_hours.dart';
import '../l10n/strings.dart';
import '../screens/pin_gate_dialog.dart';
import '../services/family_service.dart';
import '../services/office_hours_service.dart';
import '../services/pin_service.dart';
import '../services/sync_service.dart';

/// The office-hours banner (v0.6.37): one line in the circle
/// (Map tab + Circle screen) that always shows the hours and
/// whether sharing is currently ON or OFF — so a worker always
/// knows when they are monitored and when they are not.
///
/// States:
/// * Head: "Office hours 9:00–17:00, Mon–Fri · 3 of 5 agreed"
///   + an Edit button (opens the hours editor).
/// * Worker, open + accepted: green — "Monitoring 9:00–17:00,
///   Mon–Fri · Sharing ON".
/// * Worker, open + pending: orange — "Waiting for your
///   agreement" + an Answer button (re-opens the consent card
///   by clearing the overlay's dismissal — see below).
/// * Worker, open + declined: grey — "You declined — not
///   monitored" + a Change button (accept after all).
/// * Anybody, closed: grey — "Office closed — opens again
///   tomorrow at 9:00" (or "today at …" for a same-day reopen).
///
/// A family circle has no config, so this widget renders
/// nothing there.
class OfficeHoursBanner extends StatelessWidget {
  const OfficeHoursBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final office = context.watch<OfficeHoursService>();
    final family = context.watch<FamilyService>();
    final isUrdu = context.watch<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, Map<String, Object> params) =>
        trf(isUrdu, key, params);

    final config = office.config;
    if (config == null) return const SizedBox.shrink();
    final dayNames = <String>[
      t('day_mon'),
      t('day_tue'),
      t('day_wed'),
      t('day_thu'),
      t('day_fri'),
      t('day_sat'),
      t('day_sun'),
    ];
    final hoursLine =
        '${config.formatRange()}, ${config.formatDays(dayNames)}';

    if (office.amHead) {
      final workers =
          family.members.where((m) => !m.isParent).toList();
      final agreed = workers
          .where(
            (m) => office.consentStatusOf(m) == OfficeConsentStatus.accepted,
          )
          .length;
      return _bannerCard(
        context,
        icon: Icons.work_outline,
        color: Colors.blue.shade700,
        text: '${t('office_hoursTitle')}: $hoursLine\n'
            '${tf('office_headAgreed', {'agreed': agreed, 'total': workers.length})}',
        actionLabel: t('office_editHours'),
        onAction: () => _openEditor(context, office, config),
      );
    }

    final status = office.myConsentStatus;
    if (!office.isOpen()) {
      final next = office.nextOpen();
      final when = next == null
          ? ''
          : next.isToday
              ? tf('office_opensTodayAt', {'time': _hhmm(next.at)})
              : next.isTomorrow
                  ? tf('office_opensTomorrowAt', {'time': _hhmm(next.at)})
                  : tf('office_opensAt', {'time': _hhmm(next.at)});
      return _bannerCard(
        context,
        icon: Icons.work_off_outlined,
        color: Colors.grey.shade700,
        text: '${t('office_closedTitle')}\n$when',
      );
    }
    switch (status) {
      case OfficeConsentStatus.accepted:
        return _bannerCard(
          context,
          icon: Icons.visibility_outlined,
          color: Colors.green.shade700,
          text: '${t('office_monitoringTitle')}: $hoursLine\n'
              '${t('office_sharingOn')}',
        );
      case OfficeConsentStatus.pending:
        return _bannerCard(
          context,
          icon: Icons.hourglass_top_outlined,
          color: Colors.orange.shade800,
          text: '${t('office_hoursTitle')}: $hoursLine\n'
              '${t('office_waitingConsent')}',
          actionLabel: t('office_answerNow'),
          onAction: () => _decide(context, office, 'accepted'),
        );
      case OfficeConsentStatus.declined:
        return _bannerCard(
          context,
          icon: Icons.visibility_off_outlined,
          color: Colors.grey.shade700,
          text: '${t('office_hoursTitle')}: $hoursLine\n'
              '${t('office_declinedNote')}',
          actionLabel: t('office_consentAccept'),
          onAction: () => _decide(context, office, 'accepted'),
        );
    }
  }

  static Future<void> _decide(
    BuildContext context,
    OfficeHoursService office,
    String status,
  ) async {
    final ok = await office.respondConsent(status);
    if (!ok && context.mounted) {
      final isUrdu = context.read<LanguageService>().isUrdu;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr(isUrdu, 'office_consentFailed'))),
      );
    }
  }

  static Future<void> _openEditor(
    BuildContext context,
    OfficeHoursService office,
    OfficeHoursConfig config,
  ) async {
    // v0.6.38: editing the hours from the banner needs the parent
    // PIN first — same gate as the Circle screen, so the editor
    // only opens on a correct PIN.
    final sync = context.read<SyncService>();
    final pin = context.read<PinService>();
    await askParentPinForOfficeHours(
      context,
      sync: sync,
      pin: pin,
      onUnlocked: () {
        unawaited(_openEditorNow(context, office, config));
      },
    );
  }

  static Future<void> _openEditorNow(
    BuildContext context,
    OfficeHoursService office,
    OfficeHoursConfig config,
  ) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    final result = await showOfficeHoursEditor(context, config);
    if (result == null || !context.mounted) return;
    final ok = await office.proposeHours(
      startMinutes: result.start,
      endMinutes: result.end,
      days: result.days,
    );
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr(isUrdu, 'office_saveFailed'))),
      );
    }
  }

  static Widget _bannerCard(
    BuildContext context, {
    required IconData icon,
    required Color color,
    required String text,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(icon, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: color, fontSize: 13),
            ),
          ),
          if (actionLabel != null && onAction != null)
            TextButton(
              onPressed: onAction,
              child: Text(actionLabel),
            ),
        ],
      ),
    );
  }

  static String _hhmm(DateTime at) {
    final h = at.hour.toString().padLeft(2, '0');
    final m = at.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}

/// The head's office-hours editor (v0.6.37): start/end time
/// pickers + working-day chips. Saves through
/// [OfficeHoursService.proposeHours] — the new version makes
/// every worker's old consent stale, so each worker gets the
/// consent card again for the new hours.
///
/// Open it with [showOfficeHoursEditor], which returns the
/// picked (start, end, days) or null when cancelled.
Future<({int start, int end, Set<int> days})?> showOfficeHoursEditor(
  BuildContext context,
  OfficeHoursConfig config,
) =>
    showDialog<({int start, int end, Set<int> days})>(
      context: context,
      builder: (context) => OfficeHoursEditorDialog(config: config),
    );

class OfficeHoursEditorDialog extends StatefulWidget {
  const OfficeHoursEditorDialog({super.key, required this.config});

  final OfficeHoursConfig config;

  @override
  State<OfficeHoursEditorDialog> createState() =>
      _OfficeHoursEditorDialogState();
}

class _OfficeHoursEditorDialogState
    extends State<OfficeHoursEditorDialog> {
  late TimeOfDay _start;
  late TimeOfDay _end;
  late Set<int> _days;

  @override
  void initState() {
    super.initState();
    _start = TimeOfDay(
      hour: widget.config.startMinutes ~/ 60,
      minute: widget.config.startMinutes % 60,
    );
    _end = TimeOfDay(
      hour: widget.config.endMinutes ~/ 60,
      minute: widget.config.endMinutes % 60,
    );
    _days = Set.of(widget.config.days);
  }

  @override
  Widget build(BuildContext context) {
    final isUrdu = context.watch<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    final dayNames = <String>[
      t('day_mon'),
      t('day_tue'),
      t('day_wed'),
      t('day_thu'),
      t('day_fri'),
      t('day_sat'),
      t('day_sun'),
    ];
    return AlertDialog(
      title: Text(t('office_editHours')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: _timeButton(
                    label: t('office_startTime'),
                    time: _start,
                    onTap: () async {
                      final picked = await showTimePicker(
                        context: context,
                        initialTime: _start,
                      );
                      if (picked != null) setState(() => _start = picked);
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _timeButton(
                    label: t('office_endTime'),
                    time: _end,
                    onTap: () async {
                      final picked = await showTimePicker(
                        context: context,
                        initialTime: _end,
                      );
                      if (picked != null) setState(() => _end = picked);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              t('office_workingDays'),
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var d = 1; d <= 7; d++)
                  FilterChip(
                    label: Text(dayNames[d - 1]),
                    selected: _days.contains(d),
                    onSelected: (selected) => setState(() {
                      if (selected) {
                        _days.add(d);
                      } else {
                        _days.remove(d);
                      }
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              t('office_editorNote'),
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(t('cancel')),
        ),
        ElevatedButton(
          onPressed: _days.isEmpty
              ? null
              : () => Navigator.of(context).pop((
                    start: _start.hour * 60 + _start.minute,
                    end: _end.hour * 60 + _end.minute,
                    days: _days,
                  )),
          child: Text(t('save')),
        ),
      ],
    );
  }

  Widget _timeButton({
    required String label,
    required TimeOfDay time,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
          border: Border.all(color: Colors.grey.shade400),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: const TextStyle(fontSize: 12)),
            const SizedBox(height: 2),
            Text(
              time.format(context),
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
