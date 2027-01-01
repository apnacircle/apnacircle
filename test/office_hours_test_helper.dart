import 'dart:async';

import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/office_hours_service.dart';
import 'package:apnacircle/services/sync_service.dart';

/// Test double for OfficeHoursService (v0.6.37).
///
/// Home / Chat / Circle screens (and GigBlowCircleApp itself) now
/// watch OfficeHoursService, so widget tests that pump those
/// screens must provide it. This builds a REAL service wired to
/// an empty office stream and a never-firing ticker — no Firebase,
/// no pending timers — with no office config, i.e. family-circle
/// behaviour (nothing gated). Pass the test's own `sync` +
/// `family` so the service sees the same active circle.
OfficeHoursService testOfficeHours({
  required SyncService sync,
  required FamilyService family,
}) =>
    OfficeHoursService(
      sync: sync,
      family: family,
      officeStream: (_) => const Stream.empty(),
      createTimer: (_, __) {
        // Cancelled immediately: never fires, never pends, and
        // dispose() can cancel it again safely.
        final t = Timer(const Duration(days: 1), () {});
        t.cancel();
        return t;
      },
    );
