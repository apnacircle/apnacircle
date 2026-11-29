import 'dart:async';

import 'package:apnacircle/core/office_hours.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/models/member.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/office_hours_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// v0.6.37 — OfficeHoursService wiring.
///
/// The live RTDB stream is replaced with a StreamController and
/// the minute ticker with a never-firing timer, so the service is
/// tested without Firebase: config arrives from the stream, the
/// open/closed flip fires onOfficeClosed / onOfficeOpened, consent
/// resolves per member, and the head/worker rules hold. The real
/// RTDB writes (setOfficeHours / setMyOfficeConsent) return false
/// here because SyncService.isAvailable is false in tests — the
/// write paths themselves are covered by the pure-logic tests +
/// code review, not by a live database.
void main() {
  OfficeHoursConfig dayHours({int version = 1000}) =>
      const OfficeHoursConfig(
        startMinutes: 9 * 60,
        endMinutes: 17 * 60,
        days: {1, 2, 3, 4, 5},
        version: 1000,
      );

  Member member({
    required String id,
    required String name,
    required String role,
    String? consentStatus,
    int? consentVersion,
  }) =>
      Member(
        id: id,
        name: name,
        phone: '03001234567',
        role: role,
        officeConsentStatus: consentStatus,
        officeConsentVersion: consentVersion,
      );

  // Monday 2026-11-30 10:00 — inside office hours.
  final openNow = DateTime(2026, 11, 30, 10, 0);
  // Monday 2026-11-30 18:00 — after hours.
  final closedNow = DateTime(2026, 11, 30, 18, 0);

  group('OfficeHoursService', () {
    late StreamController<Map<String, dynamic>?> officeStream;
    late FakeSync sync;
    late FakeFamily family;
    late OfficeHoursService office;

    setUp(() {
      officeStream = StreamController<Map<String, dynamic>?>.broadcast();
      sync = FakeSync();
      family = FakeFamily();
      office = OfficeHoursService(
        sync: sync,
        family: family,
        officeStream: (_) => officeStream.stream,
        createTimer: (_, __) => Timer(const Duration(days: 1), () {}),
      );
    });

    tearDown(() async {
      office.dispose();
      await officeStream.close();
    });

    test('no config -> not an office circle, everything open', () {
      expect(office.isOffice, isFalse);
      expect(office.isOpen(now: openNow), isTrue);
      expect(office.isClosed, isFalse);
      expect(office.shouldPublishMyLocation(now: openNow), isTrue);
      expect(office.nextOpen(now: openNow), isNull);
    });

    test('config arrives from the stream and opens/closes by time',
        () async {
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      expect(office.isOffice, isTrue);
      expect(office.isOpen(now: openNow), isTrue);
      expect(office.isOpen(now: closedNow), isFalse);
      expect(
        office.nextOpen(now: closedNow)?.at,
        DateTime(2026, 12, 1, 9, 0),
      );
    });

    test('worker: my consent gates publishing', () async {
      sync.role = 'member';
      family.mine = member(
        id: 'u-worker',
        name: 'Waqas',
        role: 'member',
        consentStatus: 'accepted',
        consentVersion: 1000,
      );
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      expect(office.myConsentStatus, OfficeConsentStatus.accepted);
      expect(office.shouldPublishMyLocation(now: openNow), isTrue);
      expect(
        office.shouldMonitor(family.myMember!, now: openNow),
        isTrue,
      );
    });

    test('worker: pending consent -> not monitored, not publishing',
        () async {
      sync.role = 'member';
      family.mine = member(
        id: 'u-worker',
        name: 'Waqas',
        role: 'member',
      );
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      expect(office.myConsentStatus, OfficeConsentStatus.pending);
      expect(office.shouldPublishMyLocation(now: openNow), isFalse);
      expect(
        office.shouldMonitor(family.myMember!, now: openNow),
        isFalse,
      );
    });

    test('worker: stale consent (head changed hours) -> pending again',
        () async {
      sync.role = 'member';
      family.mine = member(
        id: 'u-worker',
        name: 'Waqas',
        role: 'member',
        consentStatus: 'accepted',
        consentVersion: 999, // old hours version
      );
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      expect(office.myConsentStatus, OfficeConsentStatus.pending);
      expect(office.shouldPublishMyLocation(now: openNow), isFalse);
    });

    test('worker: declined -> not monitored', () async {
      sync.role = 'member';
      family.mine = member(
        id: 'u-worker',
        name: 'Waqas',
        role: 'member',
        consentStatus: 'declined',
        consentVersion: 1000,
      );
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      expect(office.myConsentStatus, OfficeConsentStatus.declined);
      expect(
        office.shouldMonitor(family.myMember!, now: openNow),
        isFalse,
      );
    });

    test('head: never consent-gated, always publishable', () async {
      sync.role = 'parent';
      family.mine = member(id: 'u-head', name: 'Mujahid', role: 'parent');
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      expect(office.amHead, isTrue);
      expect(office.myConsentStatus, OfficeConsentStatus.accepted);
      expect(office.shouldPublishMyLocation(now: openNow), isTrue);
      expect(
        office.shouldMonitor(family.myMember!, now: openNow),
        isTrue,
      );
    });

    test('head: per-worker consent list resolves', () async {
      sync.role = 'parent';
      final agreed = member(
        id: 'u1',
        name: 'Ali',
        role: 'member',
        consentStatus: 'accepted',
        consentVersion: 1000,
      );
      final pending = member(id: 'u2', name: 'Iza', role: 'member');
      final declined = member(
        id: 'u3',
        name: 'Mehvish',
        role: 'member',
        consentStatus: 'declined',
        consentVersion: 1000,
      );
      family.all = [agreed, pending, declined];
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      expect(office.consentStatusOf(agreed), OfficeConsentStatus.accepted);
      expect(office.consentStatusOf(pending), OfficeConsentStatus.pending);
      expect(office.consentStatusOf(declined), OfficeConsentStatus.declined);
    });

    test('refresh() fires onOfficeClosed / onOfficeOpened on flip only',
        () async {
      officeStream.add(dayHours().toMap());
      await Future<void>.delayed(Duration.zero);
      // Baseline FIRST (callbacks not set yet): the stream
      // listener's own refresh() used the real clock, so the
      // stored state may be closed — establish "open at 10:00"
      // before counting anything.
      office.refresh(now: openNow);
      var closedCalls = 0;
      var openedCalls = 0;
      office.onOfficeClosed = () => closedCalls++;
      office.onOfficeOpened = () => openedCalls++;
      // Open at 10:00 — no flip (starts open).
      office.refresh(now: openNow);
      expect(closedCalls, 0);
      expect(openedCalls, 0);
      // 18:00 — flips closed.
      office.refresh(now: closedNow);
      expect(closedCalls, 1);
      // Still closed — no second fire.
      office.refresh(now: DateTime(2026, 11, 30, 19, 0));
      expect(closedCalls, 1);
      // Next morning — flips open.
      office.refresh(now: DateTime(2026, 12, 1, 9, 0));
      expect(openedCalls, 1);
    });

    test('proposeHours / respondConsent refuse when not the head / offline',
        () async {
      // No active circle + Firebase unavailable in tests.
      expect(
        await office.proposeHours(
          startMinutes: 540,
          endMinutes: 1020,
          days: {1, 2, 3, 4, 5},
        ),
        isFalse,
      );
      expect(await office.respondConsent('accepted'), isFalse);
      expect(await office.withdrawConsent(), isFalse);
    });
  });
}

/// SyncService with an overridable active circle + role (no
/// Firebase — the constructor alone is safe in tests).
class FakeSync extends SyncService {
  FakeSync() : super(AuthService());

  String role = 'member';

  @override
  String? get activeCircleId => 'c-office';

  @override
  CircleInfo? get activeCircle => CircleInfo(
        id: 'c-office',
        name: 'Office',
        role: role,
        inviteCode: '123456',
        createdAt: DateTime(2026, 11, 30),
      );
}

/// FamilyService with settable members (no Firebase).
class FakeFamily extends FamilyService {
  Member? _mine;
  List<Member> all = [];

  set mine(Member? value) => _mine = value;

  @override
  Member? get myMember => _mine;

  @override
  List<Member> get members => List.unmodifiable(all);
}
