import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/language_service.dart';
import '../core/office_hours.dart';
import '../l10n/strings.dart';
import '../services/office_hours_service.dart';
import '../services/sync_service.dart';

/// Global office-hours consent card (v0.6.37).
///
/// Sits in MaterialApp.builder — above the navigator, next to
/// JoinRequestOverlay — so a worker sees the Accept / Decline
/// card for new office hours wherever they are in the app, the
/// moment the head sets or changes them. The card stays until
/// the worker answers; dismissing it with the X hides it until
/// the hours change again (a new version = a new card).
///
/// Shown only when: the active circle is an office circle, I am
/// NOT its head, and my consent for the CURRENT hours version is
/// pending (never answered, or the head changed the hours since
/// I answered). The head never sees it (they set the hours).
class OfficeConsentOverlay extends StatefulWidget {
  const OfficeConsentOverlay({super.key, required this.child});

  /// The app below the overlay (the navigator).
  final Widget child;

  @override
  State<OfficeConsentOverlay> createState() => _OfficeConsentOverlayState();
}

class _OfficeConsentOverlayState extends State<OfficeConsentOverlay> {
  /// Hours versions the worker dismissed with the X: hidden
  /// until the head sets NEW hours (a new version). Pruned
  /// whenever the config changes.
  final Set<int> _dismissedVersions = {};

  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final office = context.watch<OfficeHoursService>();
    final sync = context.watch<SyncService>();
    final isUrdu = context.watch<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);

    final config = office.config;
    if (config == null || office.amHead) {
      return widget.child;
    }
    if (office.myConsentStatus != OfficeConsentStatus.pending) {
      return widget.child;
    }
    if (_dismissedVersions.contains(config.version)) {
      return widget.child;
    }
    _dismissedVersions.removeWhere((v) => v != config.version);

    final circleName = sync.activeCircle?.name ?? t('family');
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
    return Stack(
      children: [
        widget.child,
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: SafeArea(
            bottom: false,
            child: Material(
              color: Colors.transparent,
              child: Container(
                margin:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.orange.shade300, width: 2),
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black26,
                      blurRadius: 10,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.work_outline,
                          color: Colors.orange,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            t('office_consentTitle'),
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, size: 20),
                          // No tooltip here on purpose: this overlay
                          // sits above the Navigator, so there is
                          // no Overlay ancestor for a Tooltip to
                          // attach to (an IconButton with a tooltip
                          // throws "No Overlay widget found") — see
                          // join_request_overlay.dart.
                          onPressed: () => setState(
                            () => _dismissedVersions.add(config.version),
                          ),
                        ),
                      ],
                    ),
                    Text(
                      circleName,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      hoursLine,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      t('office_consentBody'),
                      style: const TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            onPressed: _busy
                                ? null
                                : () => _decide(context, office, 'accepted'),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.green,
                              foregroundColor: Colors.white,
                            ),
                            child: Text(t('office_consentAccept')),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton(
                            onPressed: _busy
                                ? null
                                : () => _decide(context, office, 'declined'),
                            child: Text(t('office_consentDecline')),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _decide(
    BuildContext context,
    OfficeHoursService office,
    String status,
  ) async {
    if (_busy) return;
    // Capture everything needed from context BEFORE the await —
    // the messenger + language must never be read across it.
    final messenger = ScaffoldMessenger.of(context);
    final isUrdu = context.read<LanguageService>().isUrdu;
    setState(() => _busy = true);
    final ok = await office.respondConsent(status);
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr(isUrdu, 'office_consentFailed'))),
      );
    }
    // On success the card disappears by itself: the live member
    // listener reports my consent as accepted/declined, so
    // myConsentStatus stops being pending.
  }
}
