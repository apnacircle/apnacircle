import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/activation_code.dart';
import '../core/join_request.dart';
import '../core/language_service.dart';
import '../l10n/strings.dart';
import '../services/join_request_service.dart';
import '../services/pin_service.dart';
import '../services/sync_service.dart';

/// Global join-request overlay (v0.6.34, fault #9).
///
/// ROOT CAUSE: the only live watch lived in HomeMapScreen
/// (`_ensureJoinRequestSubscription`) and only covered the ACTIVE
/// circle, and the only card with working Allow / Deny lived on
/// the Map tab. A parent on Chat / Locks / Settings, or on any
/// pushed screen, saw nothing — and a request in a non-active
/// circle was only a plain-text line ("Circle X has N requests —
/// check there") with no tap handler at all, which is the "top
/// alert that does nothing" the user reported.
///
/// This widget sits in MaterialApp.builder — above the navigator,
/// so above EVERY screen — and:
/// * starts the global watch ([JoinRequestService.watchAdminCircles])
///   for every circle this phone parents, so a request surfaces
///   wherever the parent is, in whichever circle it arrived;
/// * shows one prominent card for the newest pending request, with
///   working Allow / Deny (same wrong-PIN confirm as the Map card,
///   inline here — the overlay sits above the navigator, so no
///   dialog can be shown from it);
/// * shows ONLY for the parent: the service only ever watches
///   circles where this phone is admin, so a child phone (no admin
///   circles) never sees the card;
/// * never re-triggers for the same request: tapping the X dismisses
///   that request once (it stays dismissed until a NEW request
///   arrives), and a decision removes it from pending entirely.
///   The Map-tab card stays as the persistent surface — a dismissed
///   request is still visible (and decidable) there.
///
/// App-open only: with no Functions/Blaze deploy there is no push
/// while the app is closed (standing limit) — this fix does not
/// claim closed-app delivery.

/// Key that identifies one request (circle + child uid).
String joinRequestKey(JoinRequest req) => '${req.circleId}:${req.uid}';

/// Pick the request the overlay shows (pure, v0.6.34): the newest
/// pending request the parent has NOT dismissed. [pending] must be
/// newest-first (as [JoinRequestService.allPendingRequests] is).
/// Null when there is nothing to show.
JoinRequest? pickJoinRequestToShow(
  List<JoinRequest> pending,
  Set<String> dismissedKeys,
) {
  for (final req in pending) {
    if (!dismissedKeys.contains(joinRequestKey(req))) return req;
  }
  return null;
}

/// Localised name for a join role (v0.6.35): 'child' /
/// 'member' / 'elderly', reusing the onboarding role words so no
/// new role-name keys were needed.
String joinRoleDisplayName(bool isUrdu, String role) => tr(
      isUrdu,
      switch (normalizeJoinRole(role)) {
        'elderly' => 'onb_roleElderly',
        'member' => 'onb_roleMember',
        _ => 'onb_roleChild',
      },
    );

/// The role picker the parent uses at join approval (v0.6.35).
/// Shared by the global overlay card and the Map-tab card so both
/// offer the same three roles with the same words. [role] is the
/// currently selected role; [onChanged] fires with the parent's
/// pick — nothing is saved until Allow is tapped.
///
/// A SegmentedButton, NOT a dropdown, on purpose: the global
/// overlay sits in MaterialApp.builder ABOVE the navigator, so a
/// dropdown's menu route (Navigator.of) throws there — the same
/// reason the card carries no Tooltip. A segmented control needs
/// no Navigator and works identically on both cards.
class JoinRolePicker extends StatelessWidget {
  const JoinRolePicker({
    super.key,
    required this.isUrdu,
    required this.role,
    required this.onChanged,
    this.enabled = true,
  });

  final bool isUrdu;
  final String role;
  final ValueChanged<String> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    String t(String key) => tr(isUrdu, key);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          t('join_role_label'),
          style: const TextStyle(fontSize: 13, color: Colors.grey),
        ),
        const SizedBox(height: 4),
        SegmentedButton<String>(
          segments: [
            ButtonSegment(
              value: 'child',
              label: Text(joinRoleDisplayName(isUrdu, 'child')),
            ),
            ButtonSegment(
              value: 'member',
              label: Text(joinRoleDisplayName(isUrdu, 'member')),
            ),
            ButtonSegment(
              value: 'elderly',
              label: Text(joinRoleDisplayName(isUrdu, 'elderly')),
            ),
          ],
          selected: {normalizeJoinRole(role)},
          showSelectedIcon: false,
          onSelectionChanged: enabled
              ? (s) {
                  if (s.isNotEmpty) onChanged(s.first);
                }
              : null,
        ),
      ],
    );
  }
}

class JoinRequestOverlay extends StatefulWidget {
  const JoinRequestOverlay({super.key, required this.child});

  /// The app below the overlay (the navigator).
  final Widget child;

  @override
  State<JoinRequestOverlay> createState() => _JoinRequestOverlayState();
}

class _JoinRequestOverlayState extends State<JoinRequestOverlay> {
  /// Requests the parent dismissed with the X: shown once, then
  /// gone until a NEW request arrives. Pruned whenever the pending
  /// list changes (a decided request leaves pending anyway).
  final Set<String> _dismissed = {};

  /// Request awaiting the wrong-PIN "Allow anyway?" confirm, by key.
  String? _confirmKey;

  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ensureWatching();
    final pending = context.read<JoinRequestService>().allPendingRequests;
    _dismissed.removeWhere(
      (key) => !pending.any((r) => joinRequestKey(r) == key),
    );
    final shown = pickJoinRequestToShow(pending, _dismissed);
    if (_confirmKey != null &&
        (shown == null || joinRequestKey(shown) != _confirmKey)) {
      _confirmKey = null;
    }
  }

  /// Start (or refresh) the global watch for every circle this
  /// phone parents. Idempotent — [watchAdminCircles] only
  /// subscribes to circles not already watched and never notifies
  /// by itself — so running on every dependency change is cheap
  /// and cannot loop.
  void _ensureWatching() {
    final sync = context.read<SyncService>();
    if (!sync.isAvailable) return;
    final adminCircles = sync.myCircles.where((c) => c.isAdmin).toList();
    if (adminCircles.isEmpty) return;
    context.read<JoinRequestService>().watchAdminCircles(
          adminCircles,
          pinHash: context.read<PinService>().pinHash,
        );
  }

  @override
  Widget build(BuildContext context) {
    // Watched so a circle refresh / PIN recovery re-runs the watch
    // above (didChangeDependencies) and re-renders the card.
    context.watch<SyncService>();
    context.watch<PinService>();
    final joinRequests = context.watch<JoinRequestService>();
    final pending = joinRequests.allPendingRequests;
    final req = pickJoinRequestToShow(pending, _dismissed);
    return Stack(
      children: [
        widget.child,
        if (req != null)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              child: _JoinRequestCard(
                // Keyed per request (v0.6.35): a new request gets
                // fresh picker state, starting at ITS proposed
                // role — never the previous request's pick.
                key: ValueKey(joinRequestKey(req)),
                request: req,
                totalPending: pending.length,
                busy: _busy,
                confirmWrongPin: _confirmKey == joinRequestKey(req),
                onAllow: (role) => _decide(req, allow: true, role: role),
                onDeny: () => _decide(req, allow: false),
                onCancelConfirm: () =>
                    setState(() => _confirmKey = null),
                onDismiss: () =>
                    setState(() => _dismissed.add(joinRequestKey(req))),
              ),
            ),
          ),
      ],
    );
  }

  /// Allow / Deny (v0.6.34): same flow as the Map-tab card — a
  /// wrong-PIN Allow asks first (inline confirm, see above), the
  /// decision goes through the service, and the card disappears
  /// the moment the live listener reports the request no longer
  /// pending. A failed save leaves the card up (with a SnackBar)
  /// so the parent can retry.
  Future<void> _decide(
    JoinRequest req, {
    required bool allow,
    String role = 'child',
  }) async {
    if (_busy) return;
    final isUrdu = context.read<LanguageService>().isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final joinRequests = context.read<JoinRequestService>();
    final pin = context.read<PinService>();
    if (allow &&
        pin.pinHash != null &&
        !JoinRequestService.pinMatches(req, pin.pinHash) &&
        _confirmKey != joinRequestKey(req)) {
      // Wrong PIN typed — confirm before allowing anyway.
      setState(() => _confirmKey = joinRequestKey(req));
      return;
    }
    if (allow) {
      // v0.6.39: tier cap — do not approve a join the circle
      // cannot hold (free 10, silver 10, gold 20, platinum 40).
      // The server rules refuse the member-node write anyway, so
      // this is the parent-side friendly stop BEFORE the approval
      // is sent (a count of -1 = could not read: never block on
      // a read failure, the rules are the real gate).
      final sync = context.read<SyncService>();
      final count = await sync.fetchMemberCount(req.circleId);
      final plan = await sync.fetchCirclePlan(req.circleId);
      final cap = effectiveMemberCap(plan);
      if (count >= 0 && count >= cap) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              tf('circleFullTier', {
                'count': count.toString(),
                'cap': cap.toString(),
              }),
            ),
          ),
        );
        return;
      }
    }
    setState(() {
      _busy = true;
      _confirmKey = null;
    });
    final ok = allow
        ? await joinRequests.approve(req.circleId, req.uid, role: role)
        : await joinRequests.deny(req.circleId, req.uid);
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? (allow
                  ? tf('scr_homeAllowed', {'name': req.name})
                  : tf('scr_homeDenied', {'name': req.name}))
              : t('scr_homeDecisionFailed'),
        ),
      ),
    );
  }
}

/// The card itself: who is asking + whether the parent PIN they
/// typed matched + working Allow / Deny. Reuses the Map-tab card's
/// strings, so no new translation keys were needed.
/// v0.6.35: stateful — it holds the role the parent picked for
/// THIS request (starts at the joiner's proposed role, 'child'
/// when the request carries none) and passes it to Allow.
class _JoinRequestCard extends StatefulWidget {
  const _JoinRequestCard({
    super.key,
    required this.request,
    required this.totalPending,
    required this.busy,
    required this.confirmWrongPin,
    required this.onAllow,
    required this.onDeny,
    required this.onCancelConfirm,
    required this.onDismiss,
  });

  final JoinRequest request;
  final int totalPending;
  final bool busy;
  final bool confirmWrongPin;

  /// Called with the parent-chosen role on Allow (also on
  /// "Allow anyway" after a wrong-PIN confirm).
  final ValueChanged<String> onAllow;
  final VoidCallback onDeny;
  final VoidCallback onCancelConfirm;
  final VoidCallback onDismiss;

  @override
  State<_JoinRequestCard> createState() => _JoinRequestCardState();
}

class _JoinRequestCardState extends State<_JoinRequestCard> {
  /// The role the parent picked for this request (v0.6.35).
  /// The overlay keys this card per request, so a new request
  /// starts fresh at ITS proposed role.
  late String _role = joinRequestProposedRole(widget.request);

  @override
  Widget build(BuildContext context) {
    final request = widget.request;
    final totalPending = widget.totalPending;
    final busy = widget.busy;
    final confirmWrongPin = widget.confirmWrongPin;
    final lang = context.watch<LanguageService>();
    final isUrdu = lang.isUrdu;
    String t(String key) => tr(isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(isUrdu, key, args);
    final pinHash = context.watch<PinService>().pinHash;
    final matches = JoinRequestService.pinMatches(request, pinHash);
    final mins = DateTime.now()
        .difference(
          DateTime.fromMillisecondsSinceEpoch(request.requestedAtMs),
        )
        .inMinutes;
    final when = mins < 1
        ? t('scr_homeJustNow')
        : mins < 60
            ? tf('scr_homeMinsAgo', {'mins': mins})
            : tf('scr_homeHoursAgo', {'hours': mins ~/ 60});
    return Material(
      elevation: 8,
      color: Colors.orange.shade50,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Icon(Icons.person_add, color: Colors.orange),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    confirmWrongPin
                        ? t('scr_homeWrongCodeTitle')
                        : totalPending == 1
                            ? tf('scr_homeJoinOneChild')
                            : tf('scr_homeJoinChildren',
                                {'count': totalPending}),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                // No tooltip here on purpose: the overlay sits above
                // the navigator, so there is no Overlay ancestor for
                // a Tooltip to attach to (an IconButton with a
                // tooltip throws "No Overlay widget found" and the
                // button breaks). The X is self-evident.
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: busy ? null : widget.onDismiss,
                ),
              ],
            ),
            Text(
              '${request.name} (${request.phone}) — $when',
              style: const TextStyle(fontSize: 15),
            ),
            const SizedBox(height: 4),
            Text(
              pinHash == null
                  ? t('scr_homePinNotVerified')
                  : matches
                      ? t('scr_homePinCorrect')
                      : t('scr_homePinWrong'),
              style: TextStyle(
                fontSize: 13,
                color:
                    pinHash != null && !matches ? Colors.red : Colors.grey,
              ),
            ),
            // v0.6.35: the joiner's proposed role + the picker to
            // change it before allowing. Shown in both branches
            // (normal and wrong-PIN confirm) — the parent can
            // still change the role at confirm time.
            const SizedBox(height: 8),
            Text(
              tf('join_role_proposed', {
                'role': joinRoleDisplayName(
                  isUrdu,
                  joinRequestProposedRole(request),
                ),
              }),
              style: const TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 4),
            JoinRolePicker(
              isUrdu: isUrdu,
              role: _role,
              enabled: !busy,
              onChanged: (v) => setState(() => _role = v),
            ),
            if (confirmWrongPin) ...[
              const SizedBox(height: 8),
              Text(
                tf('scr_homeWrongCodeBody', {'name': request.name}),
                style: const TextStyle(fontSize: 14),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  FilledButton(
                    onPressed: busy ? null : () => widget.onAllow(_role),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.green,
                    ),
                    child: Text(t('scr_homeAllowAnyway')),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: busy ? null : widget.onCancelConfirm,
                    child: Text(t('cancel')),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  FilledButton(
                    onPressed: busy ? null : () => widget.onAllow(_role),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.green,
                    ),
                    child: Text(t('allowPermissions')),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: busy ? null : widget.onDeny,
                    child: Text(t('scr_homeDeny')),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
