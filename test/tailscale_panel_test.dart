import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoActionSheetAction;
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
    TailscalePeer(
      id: 'nXyZ789CNTRL',
      hostname: 'old-laptop',
      addresses: ['100.90.3.4'],
      online: false,
      exitNode: false,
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
/// Tailscale when [overTailscale], with its [status], still loading when
/// null.
Future<_Calls> _pump(
  WidgetTester tester, {
  bool on = true,
  bool overTailscale = false,
  TailscaleStatus? status = _status,
  TargetPlatform platform = TargetPlatform.android,
}) async {
  PlatformUiCapabilities.debugPlatformOverride = platform;
  tester.view
    ..physicalSize = const Size(1800, 3600)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);

  final calls = _Calls();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        tailscaleStatusProvider.overrideWith(
          (ref) async => status ?? await Completer<TailscaleStatus>().future,
        ),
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

final _exitNodeCard = find.widgetWithText(AdaptiveListTile, 'Exit node');

/// The row called [name] in the sheet of exit nodes.
Finder _node(String name) => find.widgetWithText(AdaptiveListTile, name);

Future<void> _openExitNodes(WidgetTester tester) async {
  await tester.tap(_exitNodeCard);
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
    await _pump(tester);

    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('100.101.102.103'), findsOneWidget);
    // The exit node in use, and the one chosen.
    expect(find.text('home-nas'), findsOneWidget);
    expect(find.text('home-nas • Online'), findsOneWidget);
    expect(find.byType(DropdownButtonFormField<String>), findsNothing);
  });

  testWidgets('Android: the exit node opens a sheet of nodes', (tester) async {
    final calls = await _pump(tester);

    await _openExitNodes(tester);

    expect(_node('None'), findsOneWidget);
    expect(
      find.descendant(of: _node('home-nas'), matching: find.text('Online')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: _node('old-laptop'), matching: find.text('Offline')),
      findsOneWidget,
    );
    expect(tester.widget<AdaptiveListTile>(_node('home-nas')).selected, isTrue);
    expect(find.byIcon(Icons.check), findsOneWidget);

    await tester.tap(_node('old-laptop'));
    await tester.pumpAndSettle();
    expect(calls.exitNodes, ['100.90.3.4']);
    expect(_node('old-laptop'), findsNothing);
    await _finish(tester);
  });

  testWidgets('Android: choosing none clears the exit node', (tester) async {
    final calls = await _pump(tester);

    await _openExitNodes(tester);
    await tester.tap(_node('None'));
    await tester.pumpAndSettle();

    expect(calls.exitNodes, ['']);
    await _finish(tester);
  });

  testWidgets('Android: closing the sheet, or choosing the current node, '
      'changes nothing', (tester) async {
    final calls = await _pump(tester);

    await _openExitNodes(tester);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(_node('home-nas'), findsNothing);

    await _openExitNodes(tester);
    await tester.tap(_node('home-nas'));
    await tester.pumpAndSettle();
    expect(_node('home-nas'), findsNothing);

    expect(calls.exitNodes, isEmpty);
  });

  testWidgets('Android: a long list of nodes scrolls', (tester) async {
    final calls = await _pump(
      tester,
      status: TailscaleStatus(
        state: TailscaleState.running,
        peers: [
          for (var i = 10; i < 50; i++)
            TailscalePeer(
              id: 'n$i',
              hostname: 'node-$i',
              addresses: ['100.90.5.$i'],
              online: true,
              exitNode: false,
              exitNodeOption: true,
            ),
        ],
      ),
    );

    await _openExitNodes(tester);
    await tester.scrollUntilVisible(
      _node('node-49'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(_node('node-49'));
    await tester.pumpAndSettle();

    expect(calls.exitNodes, ['100.90.5.49']);
    await _finish(tester);
  });

  testWidgets('Android: no exit node to choose before the status is read', (
    tester,
  ) async {
    await _pump(tester, status: null);

    expect(tester.widget<AdaptiveListTile>(_exitNodeCard).enabled, isFalse);
    // The one configured is still shown, by the address it is saved as.
    expect(find.text('100.90.1.2'), findsOneWidget);
    await _openExitNodes(tester);
    expect(_node('None'), findsNothing);
  });

  testWidgets('before iOS 26: a picker row, with each state in the menu', (
    tester,
  ) async {
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    final calls = await _pump(tester, platform: TargetPlatform.iOS);

    final row = find.widgetWithText(AdaptiveFormPicker<String>, 'Exit node');
    expect(
      find.descendant(of: row, matching: find.text('home-nas')),
      findsOneWidget,
    );
    await tester.tap(row);
    await tester.pumpAndSettle();

    final laptop = find.widgetWithText(
      CupertinoActionSheetAction,
      'old-laptop',
    );
    expect(
      find.descendant(of: laptop, matching: find.text('Offline')),
      findsOneWidget,
    );
    await tester.tap(laptop);
    await tester.pumpAndSettle();
    expect(calls.exitNodes, ['100.90.3.4']);
    await _finish(tester);
  });

  testWidgets('Android: turning it off asks first', (tester) async {
    final calls = await _pump(tester);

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
    final calls = await _pump(tester, overTailscale: true);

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
