import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/router_capabilities.dart';
import 'package:luci_mobile/services/addon_catalog.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/state/addon_notifier.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/router_session.dart';
import 'package:luci_mobile/state/tailscale_notifier.dart';
import 'package:luci_mobile/widgets/luci_feature_gate.dart';

const _session = RouterSession(
  routerId: 'r1',
  ipAddress: '192.168.1.1',
  sysauth: 'sid-abc',
  useHttps: false,
  token: 1,
);

/// Gives another address each time its status is read.
class _Router extends MockApiService {
  int reads = 0;
  bool answers = true;

  @override
  Future<Map<String, dynamic>> tailscaleStatus(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async {
    reads++;
    if (!answers) throw Exception('timeout');
    return {'status': 'running', 'ipv4': '100.64.0.$reads'};
  }
}

/// Shows the address in the status, as the page does.
Future<_Router> _open(WidgetTester tester) async {
  final router = _Router();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        sessionProvider.overrideWithValue(_session),
        apiServiceProvider.overrideWithValue(router),
        addonProvider(AddonCatalog.tailscale)
            .overrideWith((ref) async => const []),
      ],
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Consumer(
          builder: (context, ref, _) =>
              Text(ref.watch(tailscaleStatusProvider).value?.address ?? '-'),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return router;
}

void main() {
  group('the status', () {
    testWidgets('is read again with the settings', (tester) async {
      final router = await _open(tester);
      expect(find.text('100.64.0.1'), findsOneWidget);

      ProviderScope.containerOf(tester.element(find.byType(Text)))
          .invalidate(addonProvider(AddonCatalog.tailscale));
      await tester.pumpAndSettle();

      expect(find.text('100.64.0.2'), findsOneWidget);
      expect(router.reads, 2);
    });

    testWidgets('is read again while the page is open', (tester) async {
      final router = await _open(tester);

      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(find.text('100.64.0.2'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 1));
      expect(router.reads, 2);
    });

    testWidgets('is read again after the router did not answer', (
      tester,
    ) async {
      final router = await _open(tester);

      router.answers = false;
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(router.reads, 2);

      router.answers = true;
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(find.text('100.64.0.3'), findsOneWidget);
    });
  });

  testWidgets('an app that is too old is told apart from a missing one', (
    tester,
  ) async {
    const app = 'luci-app-tailscale-community';
    late BuildContext context;
    await tester.pumpWidget(
      Builder(
        builder: (c) {
          context = c;
          return const SizedBox();
        },
      ),
    );

    String? explain(UnavailableReason reason) =>
        FeatureAvailability.unavailable(
          reason,
          requiredPackage: app,
        ).explain(context);

    expect(
      explain(UnavailableReason.outdatedPackage),
      'Requires a newer version of $app on the router',
    );
    expect(
      explain(UnavailableReason.missingPackage),
      'Requires $app on the router',
    );
  });
}
