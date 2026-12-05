// v0.6.42 tests — Plan screen: tappable tiers + price panel +
// "I want this plan" (WhatsApp to the owner) + Contact & pay
// block (user order 5 Dec 2026).
//
// The user's report: the Platinum row's text ran OUTSIDE its box
// on the phone (plain Row, no wrapping), and the tiers were
// display-only — he wants to tap a tier and see THAT plan's
// price ($5 / $10 / $20), then tap "I want this plan" to message
// the owner on WhatsApp (+92 306 7885985) with the plan message
// prefilled, or pay by bank transfer to his UBL account
// (IBAN PK24UNIL0109000385644033, SWIFT UNILPKKA) and send the
// proof on WhatsApp.
//
// The WhatsApp launch is injected (PlanScreen.launchLink) so the
// tests record the URI instead of leaving the app; the clipboard
// channel is mocked so tap-to-copy is asserted, not assumed.
import 'package:apnacircle/core/activation_code.dart';
import 'package:apnacircle/core/language_service.dart';
import 'package:apnacircle/models/circle.dart';
import 'package:apnacircle/screens/plan_screen.dart';
import 'package:apnacircle/services/auth_service.dart';
import 'package:apnacircle/services/billing_service.dart';
import 'package:apnacircle/services/sync_service.dart';
import 'package:apnacircle/services/trial_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSync extends SyncService {
  _FakeSync(this.circle) : super(AuthService());

  final CircleInfo? circle;

  @override
  CircleInfo? get activeCircle => circle;

  @override
  String? get activeCircleId => circle?.id;
}

/// Records WhatsApp URIs instead of leaving the app. [result]
/// false simulates "WhatsApp not installed / launch failed" so
/// the copy-to-clipboard fallback can be tested.
class _FakeLauncher {
  final launched = <Uri>[];
  bool result = true;

  Future<bool> call(Uri uri) async {
    launched.add(uri);
    return result;
  }
}

void main() {
  group('v0.6.42 — Plan tiers: tappable + price panel + WhatsApp', () {
    late _FakeLauncher launcher;
    late List<String> copiedTexts;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      launcher = _FakeLauncher();
      copiedTexts = [];
      // Clipboard: intercept setData on the platform channel and
      // record the text. NOTE: SystemChannels.platform is a JSON
      // method channel (JSONMethodCodec) — decoding it with the
      // standard codec throws FormatException for every message.
      // A METHOD-call mock handler breaks this channel (it also
      // carries framework calls like setApplicationSwitcher-
      // Description), so this is a RAW message handler that only
      // answers Clipboard.setData and leaves every other message
      // unanswered (those callers are fire-and-forget).
      // Clipboard.getData is NOT used: it never completes in this
      // test zone (verified — the test hung on it).
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler('flutter/platform', (message) async {
        if (message == null) return null;
        try {
          final call =
              const JSONMethodCodec().decodeMethodCall(message);
          if (call.method == 'Clipboard.setData') {
            copiedTexts.add(
              (call.arguments as Map)['text'] as String,
            );
            return const JSONMethodCodec().encodeSuccessEnvelope(null);
          }
        } catch (_) {
          // Not a decodable method call — leave unanswered.
        }
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler('flutter/platform', null);
    });

    TrialService widgetTrial() => TrialService(
          deviceIdHashProvider: () async => 'hash-widget-phone',
        );

    Future<void> pumpPlan(
      WidgetTester tester, {
      CircleInfo? circle,
      double width = 800,
      double height = 1400,
    }) async {
      tester.view.physicalSize = Size(width, height);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final trial = widgetTrial();
      await trial.load();
      final sync = _FakeSync(
        circle ??
            const CircleInfo(
              id: 'c1',
              name: 'apna ghr',
              role: 'parent',
              inviteCode: '660287',
            ),
      );
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => LanguageService()),
            ChangeNotifierProvider.value(value: trial),
            ChangeNotifierProvider(create: (_) => BillingService()),
            ChangeNotifierProvider<SyncService>.value(value: sync),
          ],
          child: MaterialApp(
            home: Scaffold(body: PlanScreen(launchLink: launcher.call)),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tapTier(WidgetTester tester, String tierText) async {
      final row = find.text(tierText);
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
    }

    test('tierPriceUsd maps silver→5, gold→10, platinum→20', () {
      expect(tierPriceUsd(tierSilver), 5);
      expect(tierPriceUsd(tierGold), 10);
      expect(tierPriceUsd(tierPlatinum), 20);
      expect(tierPriceUsd(null), 5);
      expect(tierPriceUsd('bogus'), 5);
    });

    testWidgets('no tier selected: hint shown, panel hidden',
        (tester) async {
      await pumpPlan(tester);
      expect(find.text('Tap a plan to see its price'), findsOneWidget);
      expect(find.text('I want this plan'), findsNothing);
    });

    testWidgets('tap Silver shows \$5, tap Gold shows \$10, tap '
        'Platinum shows \$20 (with the right member cap each)',
        (tester) async {
      await pumpPlan(tester);

      await tapTier(tester, 'Silver — \$5/year · up to 10 members');
      expect(find.text('\$5'), findsOneWidget);
      expect(find.text('per year'), findsOneWidget);
      expect(find.text('Up to 10 members'), findsOneWidget);
      expect(find.text('I want this plan'), findsOneWidget);

      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      expect(find.text('\$10'), findsOneWidget);
      expect(find.text('Up to 20 members'), findsOneWidget);
      expect(find.text('\$5'), findsNothing);

      await tapTier(tester, 'Platinum — \$20/year · up to 40 members');
      expect(find.text('\$20'), findsOneWidget);
      expect(find.text('Up to 40 members'), findsOneWidget);
      expect(find.text('\$10'), findsNothing);
    });

    testWidgets('selected tier shows the checkmark (only one)',
        (tester) async {
      await pumpPlan(tester);
      expect(find.byIcon(Icons.check_circle), findsNothing);
      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
    });

    testWidgets('at 320px width no tier text overflows its card',
        (tester) async {
      await pumpPlan(tester, width: 320, height: 800);
      // The test framework fails on a RenderFlex overflow, so
      // reaching the end of this test IS the assertion — the
      // Platinum row used to run outside its box here.
      expect(
        find.text('Platinum — \$20/year · up to 40 members'),
        findsOneWidget,
      );
      await tapTier(tester, 'Platinum — \$20/year · up to 40 members');
      expect(find.text('\$20'), findsOneWidget);
      expect(find.text('Up to 40 members'), findsOneWidget);
      await tapTier(tester, 'Silver — \$5/year · up to 10 members');
      expect(find.text('\$5'), findsOneWidget);
    });

    testWidgets('"I want this plan" opens WhatsApp with the plan '
        'message (name + price + cap + circle)', (tester) async {
      await pumpPlan(tester);
      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      final button = find.text('I want this plan');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(launcher.launched, hasLength(1));
      final uri = launcher.launched.single;
      expect(uri.scheme, 'https');
      expect(uri.host, 'wa.me');
      expect(uri.pathSegments.single, '923067885985');
      final text = uri.queryParameters['text'] ?? '';
      expect(text, contains('Gold'));
      expect(text, contains('\$10'));
      expect(text, contains('20'));
      expect(text, contains('apna ghr'));
    });

    testWidgets('"I want this plan" falls back to clipboard when '
        'WhatsApp cannot open', (tester) async {
      launcher.result = false;
      await pumpPlan(tester);
      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      final button = find.text('I want this plan');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pump();
      await tester.pump();

      expect(launcher.launched, hasLength(1));
      expect(copiedTexts, hasLength(1));
      expect(copiedTexts.single, contains('Gold'));
      expect(copiedTexts.single, contains('\$10'));
      expect(
        find.text('Message copied — paste it to Mujahid on WhatsApp.'),
        findsOneWidget,
      );
    });

    testWidgets('WhatsApp row shows the number; tap opens a plain '
        'chat when no tier is selected', (tester) async {
      await pumpPlan(tester);
      final row = find.text('+92 306 7885985');
      expect(row, findsOneWidget);
      expect(find.text('Chat on WhatsApp'), findsOneWidget);
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(launcher.launched, hasLength(1));
      final uri = launcher.launched.single;
      expect(uri.pathSegments.single, '923067885985');
      expect(uri.queryParameters.containsKey('text'), isFalse);
    });

    testWidgets('WhatsApp row prefills the plan message when a '
        'tier is selected', (tester) async {
      await pumpPlan(tester);
      await tapTier(tester, 'Silver — \$5/year · up to 10 members');
      final row = find.text('+92 306 7885985');
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(launcher.launched, hasLength(1));
      final text = launcher.launched.single.queryParameters['text'] ?? '';
      expect(text, contains('Silver'));
      expect(text, contains('\$5'));
    });

    testWidgets('bank details render; tap-to-copy on IBAN works',
        (tester) async {
      await pumpPlan(tester);
      expect(find.text('United Bank Limited'), findsOneWidget);
      expect(find.text('MUJAHID SIDDIQUE'), findsOneWidget);
      expect(find.text('PK24UNIL0109000385644033'), findsOneWidget);
      expect(find.text('UNILPKKA'), findsOneWidget);

      final iban = find.text('PK24UNIL0109000385644033');
      await tester.ensureVisible(iban);
      await tester.pumpAndSettle();
      await tester.tap(iban);
      await tester.pumpAndSettle();

      expect(copiedTexts, contains('PK24UNIL0109000385644033'));
      expect(find.text('Copied'), findsOneWidget);
    });

    testWidgets('non-admin sees the head-only redeem note',
        (tester) async {
      await pumpPlan(
        tester,
        circle: const CircleInfo(
          id: 'c1',
          name: 'apna ghr',
          role: 'member',
          inviteCode: '660287',
        ),
      );
      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      expect(
        find.text('Only the circle head can redeem the code.'),
        findsOneWidget,
      );
    });

    testWidgets('admin does NOT see the head-only redeem note',
        (tester) async {
      await pumpPlan(tester);
      await tapTier(tester, 'Gold — \$10/year · up to 20 members');
      expect(
        find.text('Only the circle head can redeem the code.'),
        findsNothing,
      );
    });
  });
}
