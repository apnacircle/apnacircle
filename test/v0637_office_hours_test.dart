import 'package:apnacircle/core/office_hours.dart';
import 'package:flutter_test/flutter_test.dart';

/// v0.6.37 — office hours (pure logic).
///
/// The head sets start/end + working days; workers consent per
/// version; after hours the office circle closes completely.
/// All of this is pure (no Firebase, no widgets) so it is tested
/// here — the service/widget layers only wire it up.
void main() {
  // Monday 2026-11-30 is a Monday; use it as the anchor week.
  final monday9am = DateTime(2026, 11, 30, 9, 0);
  final monday830 = DateTime(2026, 11, 30, 8, 30);
  final monday5pm = DateTime(2026, 11, 30, 17, 0);
  final monday6pm = DateTime(2026, 11, 30, 18, 0);
  final saturday10am = DateTime(2026, 12, 5, 10, 0);
  final sunday10am = DateTime(2026, 12, 6, 10, 0);

  OfficeHoursConfig dayHours({int version = 1000}) =>
      const OfficeHoursConfig(
        startMinutes: 9 * 60,
        endMinutes: 17 * 60,
        days: {1, 2, 3, 4, 5},
        version: 1000,
      );

  OfficeHoursConfig nightHours() => const OfficeHoursConfig(
        startMinutes: 22 * 60,
        endMinutes: 6 * 60,
        days: {1, 2, 3, 4, 5},
        version: 2000,
      );

  group('OfficeHoursConfig.isOpenAt — day schedule', () {
    test('open inside the window on a working day', () {
      final c = dayHours();
      expect(c.isOpenAt(monday9am), isTrue);
      expect(c.isOpenAt(DateTime(2026, 11, 30, 12, 0)), isTrue);
      expect(c.isOpenAt(DateTime(2026, 11, 30, 16, 59)), isTrue);
    });

    test('closed before start and at/after end', () {
      final c = dayHours();
      expect(c.isOpenAt(monday830), isFalse);
      expect(c.isOpenAt(monday5pm), isFalse);
      expect(c.isOpenAt(monday6pm), isFalse);
    });

    test('closed on a non-working day', () {
      final c = dayHours();
      expect(c.isOpenAt(saturday10am), isFalse);
      expect(c.isOpenAt(sunday10am), isFalse);
    });

    test('start == end means open all day on working days', () {
      const c = OfficeHoursConfig(
        startMinutes: 0,
        endMinutes: 0,
        days: {1, 2, 3, 4, 5},
        version: 1,
      );
      expect(c.isOpenAt(DateTime(2026, 11, 30, 3, 0)), isTrue);
      expect(c.isOpenAt(saturday10am), isFalse);
    });
  });

  group('OfficeHoursConfig.isOpenAt — midnight-crossing (night shift)', () {
    test('open after start on the starting day', () {
      final c = nightHours();
      expect(c.isOpenAt(DateTime(2026, 11, 30, 22, 0)), isTrue);
      expect(c.isOpenAt(DateTime(2026, 11, 30, 23, 30)), isTrue);
    });

    test('still open after midnight on the next day', () {
      final c = nightHours();
      // Monday 22:00 shift runs into Tuesday 05:59.
      expect(c.isOpenAt(DateTime(2026, 12, 1, 2, 0)), isTrue);
      expect(c.isOpenAt(DateTime(2026, 12, 1, 5, 59)), isTrue);
      // At 06:00 the shift ends.
      expect(c.isOpenAt(DateTime(2026, 12, 1, 6, 0)), isFalse);
    });

    test('not open before start on the starting day', () {
      final c = nightHours();
      expect(c.isOpenAt(DateTime(2026, 11, 30, 21, 0)), isFalse);
    });

    test('a shift starting Friday runs into Saturday', () {
      final c = nightHours();
      expect(c.isOpenAt(DateTime(2026, 12, 4, 23, 0)), isTrue);
      expect(c.isOpenAt(DateTime(2026, 12, 5, 3, 0)), isTrue);
      // But Saturday night itself starts no shift (not a
      // working day) — Saturday 23:00 is closed.
      expect(c.isOpenAt(DateTime(2026, 12, 5, 23, 0)), isFalse);
    });
  });

  group('OfficeHoursConfig.nextOpenAt / nextChangeAt', () {
    test('closed in the morning -> next open is today at start', () {
      final c = dayHours();
      expect(c.nextOpenAt(monday830), DateTime(2026, 11, 30, 9, 0));
    });

    test('open now -> next open is null', () {
      expect(dayHours().nextOpenAt(monday9am), isNull);
    });

    test('closed after end on Friday -> next open is Monday', () {
      final c = dayHours();
      final friday6pm = DateTime(2026, 12, 4, 18, 0);
      expect(c.nextOpenAt(friday6pm), DateTime(2026, 12, 7, 9, 0));
    });

    test('overnight window ending after midnight -> next open is tonight', () {
      final c = nightHours();
      // Tuesday 07:00: Monday's shift ended at 06:00; the next
      // shift starts Tuesday 22:00.
      expect(
        c.nextOpenAt(DateTime(2026, 12, 1, 7, 0)),
        DateTime(2026, 12, 1, 22, 0),
      );
    });

    test('empty days -> never opens', () {
      const c = OfficeHoursConfig(
        startMinutes: 540,
        endMinutes: 1020,
        days: {},
        version: 1,
      );
      expect(c.nextOpenAt(monday9am), isNull);
      expect(c.nextChangeAt(monday9am), isNull);
    });
  });

  group('OfficeHoursConfig.formatRange / formatDays', () {
    test('09:00–17:00', () {
      expect(dayHours().formatRange(), '09:00–17:00');
    });

    test('Mon–Fri for a contiguous run, list otherwise', () {
      const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
      expect(dayHours().formatDays(days), 'Mon–Fri');
      const weekend = OfficeHoursConfig(
        startMinutes: 540,
        endMinutes: 1020,
        days: {6, 7},
        version: 1,
      );
      expect(weekend.formatDays(days), 'Sat–Sun');
      const scattered = OfficeHoursConfig(
        startMinutes: 540,
        endMinutes: 1020,
        days: {1, 3, 5},
        version: 1,
      );
      expect(scattered.formatDays(days), 'Mon, Wed, Fri');
    });
  });

  group('OfficeHoursConfig.fromMap / toMap', () {
    test('round-trips', () {
      final c = dayHours();
      final back = OfficeHoursConfig.fromMap(c.toMap());
      expect(back, c);
    });

    test('null / missing hours -> null (not an office circle)', () {
      expect(OfficeHoursConfig.fromMap(null), isNull);
      expect(OfficeHoursConfig.fromMap({}), isNull);
      expect(
        OfficeHoursConfig.fromMap({'startMinutes': 540}),
        isNull,
      );
    });

    test('out-of-range values are clamped, bad days dropped', () {
      final c = OfficeHoursConfig.fromMap({
        'startMinutes': -5,
        'endMinutes': 9999,
        'days': [1, 2, 9, 0, 'x'],
        'version': 42,
      });
      expect(c, isNotNull);
      expect(c!.startMinutes, 0);
      expect(c.endMinutes, 1439);
      expect(c.days, {1, 2});
      expect(c.version, 42);
    });
  });

  group('OfficeConsent + consentStatusFor', () {
    test('accepted + current version -> accepted', () {
      final c = dayHours();
      final consent =
          OfficeConsent(status: 'accepted', version: c.version);
      expect(consent.isCurrentAcceptanceFor(c), isTrue);
      expect(
        consentStatusFor(consent: consent, config: c),
        OfficeConsentStatus.accepted,
      );
    });

    test('accepted + STALE version -> pending (must agree again)', () {
      final c = dayHours();
      const consent = OfficeConsent(status: 'accepted', version: 999);
      expect(consent.isCurrentAcceptanceFor(c), isFalse);
      expect(
        consentStatusFor(consent: consent, config: c),
        OfficeConsentStatus.pending,
      );
    });

    test('declined + current version -> declined', () {
      final c = dayHours();
      final consent =
          OfficeConsent(status: 'declined', version: c.version);
      expect(
        consentStatusFor(consent: consent, config: c),
        OfficeConsentStatus.declined,
      );
    });

    test('no consent -> pending', () {
      expect(
        consentStatusFor(consent: null, config: dayHours()),
        OfficeConsentStatus.pending,
      );
    });

    test('bad status / version -> null consent', () {
      expect(OfficeConsent.fromMap({'status': 'maybe', 'version': 1}),
          isNull);
      expect(OfficeConsent.fromMap({'status': 'accepted'}), isNull);
      expect(
        OfficeConsent.fromMap({'status': 'accepted', 'version': 1000}),
        isNotNull,
      );
    });
  });

  group('shouldMonitorMember / isOfficePausedNow', () {
    OfficeConsent accepted({int version = 1000}) =>
        OfficeConsent(status: 'accepted', version: version);

    test('monitored only when open + accepted current version', () {
      final c = dayHours();
      expect(
        shouldMonitorMember(
          config: c,
          consent: accepted(),
          now: monday9am,
        ),
        isTrue,
      );
      // Closed hours.
      expect(
        shouldMonitorMember(
          config: c,
          consent: accepted(),
          now: monday6pm,
        ),
        isFalse,
      );
      // Stale consent.
      expect(
        shouldMonitorMember(
          config: c,
          consent: accepted(version: 999),
          now: monday9am,
        ),
        isFalse,
      );
      // Declined.
      expect(
        shouldMonitorMember(
          config: c,
          consent:
              const OfficeConsent(status: 'declined', version: 1000),
          now: monday9am,
        ),
        isFalse,
      );
      // No consent at all.
      expect(
        shouldMonitorMember(config: c, consent: null, now: monday9am),
        isFalse,
      );
      // Not an office circle at all.
      expect(
        shouldMonitorMember(
          config: null,
          consent: accepted(),
          now: monday9am,
        ),
        isFalse,
      );
    });

    test('isOfficePausedNow mirrors the same rule from raw maps', () {
      final officeMap = dayHours().toMap();
      final consentMap = {'status': 'accepted', 'version': 1000};
      expect(
        isOfficePausedNow(
          officeMap: officeMap,
          consentMap: consentMap,
          now: monday9am,
        ),
        isFalse,
      );
      // Closed hours -> paused.
      expect(
        isOfficePausedNow(
          officeMap: officeMap,
          consentMap: consentMap,
          now: monday6pm,
        ),
        isTrue,
      );
      // No consent -> paused even during open hours.
      expect(
        isOfficePausedNow(
          officeMap: officeMap,
          consentMap: null,
          now: monday9am,
        ),
        isTrue,
      );
      // No office map (family circle) -> never paused.
      expect(
        isOfficePausedNow(
          officeMap: null,
          consentMap: null,
          now: monday9am,
        ),
        isFalse,
      );
    });
  });

  group('nextOpenInfo', () {
    test('today / tomorrow flags', () {
      final c = dayHours();
      final today = nextOpenInfo(c, monday830)!;
      expect(today.isToday, isTrue);
      expect(today.isTomorrow, isFalse);
      final friday6pm = DateTime(2026, 12, 4, 18, 0);
      final monday = nextOpenInfo(c, friday6pm)!;
      expect(monday.isToday, isFalse);
      expect(monday.isTomorrow, isFalse);
      final saturday = nextOpenInfo(c, DateTime(2026, 12, 5, 10, 0))!;
      expect(saturday.isTomorrow, isFalse); // opens Monday, not Sunday
      final sunday = nextOpenInfo(c, DateTime(2026, 12, 6, 10, 0))!;
      expect(sunday.isTomorrow, isTrue); // opens Monday
    });

    test('null when open now', () {
      expect(nextOpenInfo(dayHours(), monday9am), isNull);
    });
  });
}
