import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/circle_role.dart';
import '../core/escape_gate.dart';
import '../core/language_service.dart';
import '../l10n/strings.dart';
import '../models/circle.dart';
import '../services/auth_service.dart';
import '../services/family_service.dart';
import '../services/firebase_bootstrap.dart';
import '../services/onboarding_service.dart';
import '../services/pin_service.dart';
import '../services/sync_service.dart';
import 'auth_screen.dart';
import 'join_request_screen.dart';
import 'pin_gate_dialog.dart';

/// Account & Circles (v0.3, 22 Nov 2026).
///
/// This is where the two-phone test happens:
/// 1. PARENT phone: sign in, "Create a circle", share the 6-digit
///    invite code with the child.
/// 2. CHILD phone: sign in, "Join a circle", type the code + their
///    mobile number (v0.6.14 — both required), role
///    "child". Both phones now see the same circle.
/// 3. Parent changes a lock / alert on the parent phone -> the
///    child's phone gets it live. The child's live location shows
///    on the parent's map.
///
/// Multi-circle: one account can be a member of one circle and
/// admin (parent) of other circles — each circle has its own role,
/// PIN and locks. Switch the active circle here.
///
/// Parent-phone-loss recovery: signing in on a NEW phone restores
/// the circles (they belong to the account). "Restore my circles"
/// also pulls the parent PIN hash from any circle where this
/// account is the parent, so the same PIN works on the new phone.
class CircleScreen extends StatefulWidget {
  const CircleScreen({super.key});
  @override
  State<CircleScreen> createState() => _CircleScreenState();
}

class _CircleScreenState extends State<CircleScreen> {
  final _circleName = TextEditingController();
  final _inviteCode = TextEditingController();
  // v0.6.14: the member's mobile number, typed WITH the invite
  // code at join time — both required. Gmail logins carry no
  // number, and without one the SIM-call overlay can never match
  // the member, so no card appears at all.
  final _joinPhone = TextEditingController();
  String _joinRole = 'child';
  bool _busy = false;
  String? _error;
  String? _info;

  @override
  void dispose() {
    _circleName.dispose();
    _inviteCode.dispose();
    _joinPhone.dispose();
    super.dispose();
  }

  Future<void> _restore() async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    final sync = context.read<SyncService>();
    final pin = context.read<PinService>();
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    await sync.refreshMyCircles();
    // Parent PIN recovery: for every circle where I am the parent,
    // adopt its stored PIN hash if this phone has no PIN yet.
    // v0.6.34 QA: this used to `break` on the first NON-parent
    // circle, so when the parent circle was not first in the list
    // the PIN was never recovered.
    var restoredPin = false;
    for (final c in sync.myCircles) {
      if (pin.hasPin) break;
      if (c.role != 'parent') continue;
      final hash = await sync.fetchPinHash(c.id);
      if (hash != null) {
        await pin.adoptHash(hash);
        restoredPin = true;
        break;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _info = restoredPin
          ? tr(isUrdu, 'onb_circleRestoredPin')
          : tr(isUrdu, 'onb_circleRestored');
    });
  }

  Future<void> _createCircle() async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    final sync = context.read<SyncService>();
    final pin = context.read<PinService>();
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    final (circle, err) = await sync.createCircle(
      _circleName.text,
      pinHash: pin.pinHash,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = err;
      _info = circle == null
          ? null
          : trf(isUrdu, 'onb_circleCreated', {
              'name': circle.name,
              'code': circle.inviteCode,
            });
    });
    if (circle != null) _circleName.clear();
  }

  Future<void> _confirmDeleteCircle(CircleInfo c) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(trf(isUrdu, 'onb_circleDeleteTitle', {'name': c.name})),
        content: Text(tr(isUrdu, 'onb_circleDeleteBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr(isUrdu, 'cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr(isUrdu, 'delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // PIN-gate: deleting a circle is destructive — the same
    // parent PIN as removing a member.
    await askParentPin(
      context,
      onUnlocked: () {
        unawaited(_doDeleteCircle(c));
      },
    );
  }

  Future<void> _doDeleteCircle(CircleInfo c) async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    final ok = await context.read<SyncService>().deleteCircle(c.id);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _info = ok
          ? trf(isUrdu, 'onb_circleDeleted', {'name': c.name})
          : null;
      _error = ok
          ? null
          : trf(isUrdu, 'onb_circleDeleteFailed', {'name': c.name});
    });
  }

  Future<void> _joinCircle() async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    final sync = context.read<SyncService>();
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    final (circle, err) = await sync.joinCircle(
      _inviteCode.text,
      phoneNumber: _joinPhone.text,
      role: _joinRole,
      isUrdu: isUrdu,
    );
    if (!mounted) return;
    if (circle != null) {
      // v0.6.13 (offline rule): cache the parent PIN hash now, so
      // this phone's PIN gates work even before the next start —
      // never leave a member's phone with no local copy after its
      // first sync.
      await sync.cacheParentPinHash(context.read<PinService>());
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = err;
      _info = circle == null
          ? null
          : trf(isUrdu, 'onb_circleJoined', {
              'name': circle.name,
              'role': circle.role,
            });
    });
    if (circle != null) _inviteCode.clear();
    if (circle != null) _joinPhone.clear();
  }

  /// Escape-hatch gate (v0.6.13, part E; v0.6.35: covers member
  /// too): a CHILD or a MEMBER signing out or deleting their
  /// account must first enter the parent PIN — the SAME parent PIN
  /// that unlocks apps (one PIN for everything). Signing out is how
  /// a child or member drops out of the circle silently, so it is
  /// gated exactly like deleting. Parent and elderly roles: never
  /// gated. No hash anywhere (never set, or offline with nothing
  /// stored) = fail closed: the escape is blocked, with a plain
  /// message, never let through unverified.
  Future<bool> _passEscapeGate() async {
    final isUrdu = context.read<LanguageService>().isUrdu;
    final sync = context.read<SyncService>();
    if (!childEscapeNeedsParentPin(sync.activeCircle?.role)) return true;
    final hash = await resolveParentPinHash(
      sync: sync,
      pin: context.read<PinService>(),
    );
    if (!mounted) return false;
    if (hash == null) {
      setState(
          () => _error = tr(isUrdu, 'onb_circleNeedPin'));
      return false;
    }
    var passed = false;
    await askParentPin(
      context,
      expectedHash: hash,
      onUnlocked: () => passed = true,
    );
    return passed;
  }

  Future<void> _signOut() async {
    if (!await _passEscapeGate()) return;
    await _doSignOut();
  }

  Future<void> _doSignOut() async {
    await context.read<AuthService>().signOut();
    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => const AuthScreen()),
    );
  }

  Future<void> _deleteAccount() async {
    if (!await _passEscapeGate()) return;
    await _doDeleteAccount();
  }

  Future<void> _doDeleteAccount() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr(
            context.read<LanguageService>().isUrdu,
            'onb_deleteAccountTitle')),
        content: Text(tr(context.read<LanguageService>().isUrdu,
            'onb_deleteAccountBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr(
                context.read<LanguageService>().isUrdu, 'cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr(
                context.read<LanguageService>().isUrdu, 'delete')),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    // v0.6.34 QA: this path used to delete only the Auth account
    // and leave the RTDB member nodes + profile behind (the
    // Settings delete path removes them first — see
    // SettingsScreen._deleteAccount). Same order here: RTDB data
    // first, then the Auth account, then clear local data except
    // the per-device trial cache.
    final sync = context.read<SyncService>();
    final auth = context.read<AuthService>();
    if (sync.isAvailable) await sync.deleteMyAccountData();
    final err = await auth.deleteAccount();
    if (!mounted) return;
    if (err != null) {
      setState(() => _error = err);
    } else {
      final prefs = await SharedPreferences.getInstance();
      final trialCache = <String, String>{};
      for (final key in prefs.getKeys()) {
        if (key.startsWith('trial_state_v1')) {
          final value = prefs.getString(key);
          if (value != null) trialCache[key] = value;
        }
      }
      await prefs.clear();
      for (final e in trialCache.entries) {
        await prefs.setString(e.key, e.value);
      }
      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => const AuthScreen()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthService>();
    final sync = context.watch<SyncService>();
    final lang = context.watch<LanguageService>();
    String t(String key) => tr(lang.isUrdu, key);
    String tf(String key, [Map<String, Object> args = const {}]) =>
        trf(lang.isUrdu, key, args);
    final live = FirebaseBootstrap.available && auth.signedIn;

    if (!live) {
      return Scaffold(
        appBar: AppBar(title: Text(t('onb_circleTitle'))),
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                t('onb_circleOffline'),
                style: const TextStyle(fontSize: 16),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const AuthScreen()),
                ),
                child: Text(t('onb_circleSignIn')),
              ),
            ],
          ),
        ),
      );
    }

    final identity =
        auth.email ?? auth.phoneNumber ?? t('onb_accountFallback');
    // v0.6.27: I was removed from a circle — say so plainly, with
    // a way back in (join again with the parent's code below).
    final family = context.watch<FamilyService>();
    final removedNotice = family.removedNotice;
    return Scaffold(
      appBar: AppBar(title: Text(t('onb_circleTitle'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (removedNotice != null)
            Card(
              color: Colors.orange.shade50,
              child: ListTile(
                leading: const Icon(Icons.info_outline, color: Colors.orange),
                title: Text(removedNotice),
                trailing: TextButton(
                  onPressed: family.clearRemovedNotice,
                  child: Text(t('onb_dismiss')),
                ),
              ),
            ),
          ListTile(
            leading: const Icon(Icons.account_circle),
            title: Text(identity),
            subtitle: Text(
              tf('onb_circleLiveSync', {'count': sync.myCircles.length}),
            ),
          ),
          const Divider(),
          Text(
            t('onb_circleMyCircles'),
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          Text(
            t('onb_circleMyCirclesNote'),
            style: const TextStyle(fontSize: 13, color: Colors.grey),
          ),
          if (sync.myCircles.isNotEmpty)
            RadioGroup<String>(
              groupValue: sync.activeCircleId,
              onChanged: (v) {
                if (v != null) sync.setActiveCircle(v);
              },
              child: Column(
                children: [
                  for (final c in sync.myCircles)
                    RadioListTile<String>(
                      // v0.6.35 part 4: a CLEAR role badge per circle
                      // next to the name — Admin / Child / Member /
                      // Elderly, translated, never the raw stored
                      // role string. One account can admin one
                      // circle and be a child in another, so the
                      // badge (not just the subtitle) must say
                      // which is which at a glance. The radio
                      // switch behaviour is unchanged.
                      title: Row(
                        children: [
                          Expanded(child: Text(c.name)),
                          const SizedBox(width: 8),
                          Chip(
                            label: Text(
                              circleRoleLabel(c.role, lang.isUrdu),
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            backgroundColor: circleRoleIsAdmin(c.role)
                                ? Colors.green.shade100
                                : Colors.blueGrey.shade100,
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            padding: EdgeInsets.zero,
                          ),
                        ],
                      ),
                      subtitle: Text(
                        c.inviteCode.isNotEmpty
                            ? tf('onb_circleRoleCode', {
                                'role': circleRoleLabel(c.role, lang.isUrdu),
                                'code': c.inviteCode,
                              })
                            : tf('onb_circleRoleOnly', {
                                'role': circleRoleLabel(c.role, lang.isUrdu),
                              }),
                      ),
                      value: c.id,
                      // v0.6.28: delete a circle I parent — circles
                      // created by accident (empty name becomes
                      // "Family") used to linger with no way to
                      // remove them. PIN-gated, like removing a
                      // member. Members see only their own circles
                      // (no delete button on a circle I don't parent).
                      secondary: c.role == 'parent'
                          ? IconButton(
                              icon: const Icon(
                                Icons.delete_outline,
                                color: Colors.red,
                              ),
                              tooltip: t('onb_circleDeleteTooltip'),
                              onPressed:
                                  _busy ? null : () => _confirmDeleteCircle(c),
                            )
                          : null,
                    ),
                ],
              ),
            ),
          if (sync.myCircles.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(t('onb_circleNoneYet')),
            ),
          const SizedBox(height: 8),
          OutlinedButton(
            onPressed: _busy ? null : _restore,
            child: Text(t('onb_circleRestore')),
          ),
          const Divider(height: 32),
          Text(
            t('onb_circleCreateHeading'),
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _circleName,
            decoration: InputDecoration(
              labelText: t('onb_circleNameLabel'),
              hintText: 'e.g. Family',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _busy ? null : _createCircle,
            child: Text(t('onb_circleCreateBtn')),
          ),
          const Divider(height: 32),
          // v0.6.30: a CHILD never joins directly from here — the
          // request goes to the parent, who Allows / Denies it.
          // Parents / elderly / members join as before.
          if (context.watch<OnboardingService>().isChild) ...[
            Text(
              t('onb_circleJoinHeading'),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              t('onb_circleJoinChildNote'),
              style: const TextStyle(fontSize: 14, color: Colors.grey),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const JoinRequestScreen(),
                        ),
                      ),
              child: Text(t('onb_sendJoinRequest')),
            ),
          ] else ...[
            Text(
              t('onb_circleJoinHeading2'),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _inviteCode,
              keyboardType: TextInputType.number,
              maxLength: 6,
              decoration: InputDecoration(
                labelText: t('onb_inviteCodeLabel'),
                hintText: 'e.g. 482913',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _joinPhone,
              keyboardType: TextInputType.phone,
              decoration: InputDecoration(
                labelText: t('onb_circleMyMobile'),
                hintText: 'e.g. 03001234567',
                helperText: t('onb_circlePhoneHelper'),
                border: const OutlineInputBorder(),
              ),
            ),
            DropdownButtonFormField<String>(
              initialValue: _joinRole,
              decoration: InputDecoration(labelText: t('onb_circleMyRole')),
              items: [
                DropdownMenuItem(value: 'child', child: Text(t('onb_roleChild'))),
                DropdownMenuItem(
                    value: 'elderly', child: Text(t('onb_roleElderly'))),
                DropdownMenuItem(
                    value: 'member', child: Text(t('onb_roleMember'))),
              ],
              onChanged: (v) {
                if (v != null) setState(() => _joinRole = v);
              },
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: _busy ? null : _joinCircle,
              child: Text(t('onb_circleJoinBtn')),
            ),
          ],
          if (_busy)
            const Padding(
              padding: EdgeInsets.only(top: 16),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child:
                  Text(_error!, style: const TextStyle(color: Colors.red)),
            ),
          if (_info != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                _info!,
                style: const TextStyle(color: Colors.green),
              ),
            ),
          const Divider(height: 32),
          OutlinedButton(
            onPressed: _busy ? null : _signOut,
            child: Text(t('onb_signOut')),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _busy ? null : _deleteAccount,
            child: Text(
              t('onb_deleteMyAccount'),
              style: const TextStyle(color: Colors.red),
            ),
          ),
        ],
      ),
    );
  }
}
