import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luci_mobile/models/tailscale_status.dart';
import 'package:luci_mobile/services/addon_planner.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/tailscale_notifier.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:luci_mobile/widgets/tailscale_panel.dart';
import 'package:material_ui/material_ui.dart';

/// What the panel asked for.
class _Calls {
  final List<bool> service = <bool>[];
  final List<String> exitNodes = <String>[];
}

/// Records what the panel asks for, instead of writing it to a router.
class _Mutations extends TailscaleMutations {
  _Mutations(super.ref, this.calls);

  final _Calls calls;

  @override
  Future<ApplyOutcome?> setServiceEnabled(
    AddonSection settings,
    bool enabled, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    calls.service.add(enabled);
    return null;
  }

  @override
  Future<ApplyOutcome?> setExitNode(
    AddonSection settings,
    String address, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    calls.exitNodes.add(address);
    return null;
  }
}

const _status = TailscaleStatus(
  state: TailscaleState.running,
  address: '100.101.102.103',
  peers: [
    TailscalePeer(
      id: 'nAbC123CNTRL',
      hostname: 'home-nas',
      addresses: ['100.90.1.2'],
      online: true,
      exitNode: true,
      exitNodeOption: true,
    ),
  ],
);

AddonSection _settings({required bool on}) => AddonSection(
  name: 'settings',
  label: 'settings',
  values: {'service_enabled': on ? '1' : '0', 'exit_node': '100.90.1.2'},
);

/// Shows the panel for a router whose Tailscale is [on], reached over
/// Tailscale when [overTailscale].
Future<_Calls> _pump(
  WidgetTester tester, {
  required bool on,
  bool overTailscale = false,
}) async {
  PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
  tester.view
    ..physicalSize = const Size(1800, 3600)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);

  final calls = _Calls();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        tailscaleStatusProvider.overrideWith((ref) async => _status),
        overTailscaleProvider.overrideWithValue(overTailscale),
        tailscaleMutationsProvider.overrideWith(
          (ref) => _Mutations(ref, calls),
        ),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              TailscalePanel(settings: _settings(on: on), editable: true),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return calls;
}

Future<void> _toggle(WidgetTester tester) async {
  await tester.tap(find.text('Run Tailscale'));
  await tester.pumpAndSettle();
}

/// Lets the apply report that follows a change run out.
Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 10));
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('Android: shows what Tailscale is doing now', (tester) async {
    await _pump(tester, on: true);

    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('100.101.102.103'), findsOneWidget);
    // The exit node in use, and the one chosen in the picker; a dropdown
    // may build its items more than once.
    expect(find.text('home-nas'), findsOneWidget);
    expect(find.text('home-nas (online)'), findsWidgets);
  });

  testWidgets('Android: turning it off asks first', (tester) async {
    final calls = await _pump(tester, on: true);

    await _toggle(tester);

    expect(find.text('Turn off Tailscale?'), findsOneWidget);
    expect(
      find.textContaining('can no longer reach this router'),
      findsOneWidget,
    );
    expect(find.textContaining('cuts this connection'), findsNothing);

    // Cancelling leaves it on.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(calls.service, isEmpty);
  });

  testWidgets('Android: over Tailscale, it warns the app is cut off', (
    tester,
  ) async {
    final calls = await _pump(tester, on: true, overTailscale: true);

    await _toggle(tester);

    expect(find.text('Turn off Tailscale?'), findsOneWidget);
    expect(find.textContaining('cuts this connection'), findsOneWidget);

    await tester.tap(find.text('Turn off'));
    await tester.pumpAndSettle();
    expect(calls.service, [false]);
    await _finish(tester);
  });

  testWidgets('Android: turning it on does not ask', (tester) async {
    final calls = await _pump(tester, on: false);

    await _toggle(tester);

    expect(find.text('Turn off Tailscale?'), findsNothing);
    expect(calls.service, [true]);
    await _finish(tester);
  });
}
