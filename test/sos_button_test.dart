import 'package:apnacircle/core/alerts.dart';
import 'package:apnacircle/core/language_service.dart';
import 'office_hours_test_helper.dart';
import 'package:apnacircle/screens/home_map_screen.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/billing_service.dart';
import 'package:apnacircle/services/family_service.dart';
import 'package:apnacircle/services/chat_delete_service.dart';
import 'package:apnacircle/services/call_service.dart';
import 'package:apnacircle/services/alert_history_service.dart';
import 'package:apnacircle/services/notification_service.dart';
import 'package:apnacircle/services/sms_location_service.dart';
import 'package:apnacircle/services/sos_sms_service.dart';
import 'package:apnacircle/services/media_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/services/pin_service.dart';
import 'package:apnacircle/services/onboarding_service.dart';
import 'package:apnacircle/services/join_request_service.dart';
import 'package:apnacircle/services/trial_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v0.6.42 — the SOS buttons moved from the Map tab to the Alerts
/// tab (user: "jab wo Alert ka button hai to Alert mein jana
/// chahiye, Map wale mein nahi hona chahiye").
///
/// History: v0.6.1 regression test for the SOS button layout bug
/// reported from the user's phone (23 Nov 2026 ~09:24 PKT): on
/// the Map screen the red floating SOS button covered the last
/// member row (Ammi), and its label read "SOS SOS" (the Icons.sos
/// glyph IS the letters SOS, next to a Text('SOS') label). The
/// fix then was a non-text siren icon (Icons.emergency) + 88 px
/// bottom padding on the members list. v0.6.42 removes the
/// floating buttons from the Map entirely — big red SOS +
/// orange SMS SOS buttons at the top of the Alerts tab — so the
/// cover-the-last-row problem cannot come back, and the label
/// still reads "SOS" exactly once.
///
/// FINDER QUIRK: FilledButton.icon is a factory returning the
/// private _FilledButtonWithIcon (a FilledButton subclass), so
/// find.byType(FilledButton) and widgetWithText(FilledButton, …)
/// never match it (byType is an exact-runtimeType match). Match
/// by `is FilledButton` instead (see [_filledButtonWithLabel]).
/// The Alerts tab ALSO has an "SOS" alert switch, so a bare
/// find.text('SOS') finds two widgets — always scope to the
/// button.
Finder _filledButtonWithLabel(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate((w) => w is FilledButton),
    );
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FamilyService family;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});

    // Geolocator: permission denied, so HomeMapScreen's location
    // loop returns early instead of calling the real GPS plugin.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (call) async {
        if (call.method == 'checkPermission') return 0; // denied
        return null;
      },
    );

    // connectivity_plus: pretend we are on Wi-Fi (online), so the
    // screen never shows the offline banner or the SMS dialog.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (call) async {
        if (call.method == 'checkConnectivity') return <String>['wifi'];
        return null;
      },
    );

    // connectivity_plus event channel: accept the 'listen' call and
    // never emit an event (an unmocked event channel would deliver
    // an error into the offline stream with no error handler).
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
      'dev.fluttercommunity.plus/connectivity_status',
      (message) async {
        const codec = StandardMethodCodec();
        final call = codec.decodeMethodCall(message);
        if (call.method == 'listen' || call.method == 'cancel') {
          return codec.encodeSuccessEnvelope(null);
        }
        return null;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(
      'dev.fluttercommunity.plus/connectivity_status',
      null,
    );
  });

  Future<void> pumpHome(WidgetTester tester) async {
    final auth = AuthService();
    final sync = SyncService(auth);
    family = FamilyService()..attachSync(sync);
    final sms = SmsLocationService();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => LanguageService()),
          ChangeNotifierProvider.value(value: auth),
          ChangeNotifierProvider.value(value: sync),
          ChangeNotifierProvider.value(value: PinService()),
          ChangeNotifierProvider.value(value: OnboardingService()),
          ChangeNotifierProvider.value(value: JoinRequestService(sync: sync, auth: auth)),
          ChangeNotifierProvider(create: (_) => TrialService()),
          ChangeNotifierProvider(create: (_) => BillingService()),
          ChangeNotifierProvider.value(
            value: NotificationService(sync),
          ),
          ChangeNotifierProvider.value(value: family),
          // v0.6.37: Home / Chat / Circle screens watch
          // OfficeHoursService (the app always provides it).
          ChangeNotifierProvider.value(
            value: testOfficeHours(sync: sync, family: family),
          ),
          ChangeNotifierProvider.value(
            value: CallService(family: family),
          ),
          ChangeNotifierProvider.value(
            value: AlertHistoryService(family: family),
          ),
          ChangeNotifierProvider.value(
            value: ChatDeleteService(family: family),
          ),
            Provider.value(value: MediaService(sync)),
          Provider.value(value: sms),
          // v0.6.42: the SOS buttons (now on the Alerts tab) read
          // SosSmsService when pressed — provide it as the app does.
          Provider.value(value: SosSmsService(sms)),
        ],
        child: const MaterialApp(home: HomeMapScreen()),
      ),
    );
    // No pumpAndSettle: the screen runs a 60 s periodic location
    // timer, which would make pumpAndSettle time out.
    await tester.pump();
    await tester.pump();
    await tester.pump();
    // v0.6.19: the members list is collapsed by default — expand
    // it so the member rows are laid out and tappable.
    await tester.tap(find.textContaining('Family ('));
    await tester.pump();
  }

  Future<void> openAlertsTab(WidgetTester tester) async {
    await tester.tap(find.text('Alerts'));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('SOS button lives on the Alerts tab: label once, '
      'siren icon, big red button', (tester) async {
    await pumpHome(tester);
    await openAlertsTab(tester);

    // One "SOS" text inside the button — the old button showed
    // "SOS SOS". (The Alerts tab also has an "SOS" alert switch;
    // scope the check to the button itself.)
    final sosButton = _filledButtonWithLabel('SOS');
    expect(sosButton, findsOneWidget);
    expect(
      find.descendant(of: sosButton, matching: find.text('SOS')),
      findsOneWidget,
    );
    // The icon must not be the letters-SOS glyph anymore.
    expect(find.byIcon(Icons.sos), findsNothing);
    expect(find.byIcon(Icons.emergency), findsOneWidget);
    // Still a big red button — now a FilledButton on the Alerts
    // tab, not a floating button on the Map.
    final button = tester.widget<FilledButton>(sosButton);
    expect(
      button.style?.backgroundColor?.resolve(<WidgetState>{}),
      Colors.red,
    );

    // Dispose the screen so its 60 s location timer is cancelled.
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
  });

  testWidgets('Map tab shows NO SOS button anymore (moved to Alerts)',
      (tester) async {
    await pumpHome(tester);

    // Map tab is the default tab: no SOS button anywhere on it.
    expect(find.text('SOS'), findsNothing);
    expect(find.byIcon(Icons.emergency), findsNothing);

    // Switch to Alerts: the SOS button is there.
    await openAlertsTab(tester);
    expect(_filledButtonWithLabel('SOS'), findsOneWidget);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
  });

  testWidgets('SMS SOS appears on Alerts only when the SOS-by-SMS '
      'alert is ON', (tester) async {
    await pumpHome(tester);
    await openAlertsTab(tester);

    // Default OFF: no SMS SOS button.
    expect(find.text('SMS SOS'), findsNothing);

    // Turn the "SOS by SMS" alert ON (demo member is the parent,
    // so no PIN is needed).
    family.setAlert('me', AlertType.sosSms, true);
    await tester.pump();

    expect(find.text('SMS SOS'), findsOneWidget);
    // Orange button below the red SOS button.
    final smsButton = tester.widget<FilledButton>(
      _filledButtonWithLabel('SMS SOS'),
    );
    expect(
      smsButton.style?.backgroundColor?.resolve(<WidgetState>{}),
      Colors.orange,
    );

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
  });
}
