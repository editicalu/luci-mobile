import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoActionSheetAction, CupertinoIcons;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luci_mobile/models/travelmate_network.dart';
import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/models/wifi_scan_result.dart';
import 'package:luci_mobile/screens/wifi_scan_screen.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/travelmate_notifier.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:luci_mobile/widgets/travelmate_panel.dart';
import 'package:material_ui/material_ui.dart';

const _hotel = TravelmateNetwork(
  section: 'sta_hotel',
  radio: 'radio0',
  ssid: 'Hotel',
  hasPassword: true,
);
const _train = TravelmateNetwork(
  section: 'sta_train',
  radio: 'radio0',
  ssid: 'Train',
  secured: false,
  enabled: false,
);
const _lounge = TravelmateNetwork(
  section: 'sta_lounge',
  radio: 'radio1',
  ssid: 'Lounge',
  hasPassword: true,
);

const _setup = TravelmateSetup(
  enabled: true,
  uplinkInterface: 'trm_wwan',
  radios: ['radio0', 'radio1'],
  networks: [_hotel, _train, _lounge],
);

const _onHotel = TravelmateStatus(
  radio: 'radio0',
  ssid: 'Hotel',
  signal: -52,
  address: '10.1.2.3',
  connected: true,
);

TravelmateNearby _nearby(String ssid, int signal) => (
  radio: 'radio0',
  network: WifiScanResult.fromJson({
    'ssid': ssid,
    'bssid': 'AA:BB:CC:11:22:33',
    'channel': 6,
    'signal': signal,
    'encryption': {'enabled': false},
  }),
);

class _Radios extends AppState {
  _Radios()
    : super.forTesting(
        apiService: MockApiService(),
        authService: MockAuthService(),
      );

  @override
  List<Map<String, String>> getAvailableRadioDevices() => [
    {'radioName': 'radio0', 'band': '2.4 GHz', 'ifname': 'phy0-ap0'},
    {'radioName': 'radio1', 'band': '5 GHz', 'ifname': 'phy1-ap0'},
  ];
}

/// What the panel asked for.
class _Calls {
  final List<String> connected = <String>[];
  final List<String?> passwords = <String?>[];
  final List<String> forgotten = <String>[];
  final List<List<String>> orders = <List<String>>[];
}

/// Records what the panel asks for, instead of writing it to a router.
class _Mutations extends TravelmateMutations {
  _Mutations(super.ref, this.calls, this.outcome);

  final _Calls calls;
  final TravelmateOutcome? outcome;

  static const _write = [
    UciSet('wireless', section: 'any', values: {'disabled': '1'}),
  ];

  @override
  Future<TravelmateSwitch?> planConnectSaved(
    TravelmateNetwork saved, {
    String? password,
  }) async {
    calls.connected.add(saved.ssid);
    calls.passwords.add(password);
    return const TravelmateSwitch(_write);
  }

  @override
  Future<ApplyOutcome?> connect(
    TravelmateTarget target,
    TravelmateSwitch plan, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) => apply(plan.operations);

  @override
  Future<List<UciOperation>> planForget(TravelmateNetwork saved) async {
    calls.forgotten.add(saved.ssid);
    return _write;
  }

  @override
  Future<List<UciOperation>> planOrder(List<String> sections) async {
    calls.orders.add(sections);
    return _write;
  }

  @override
  Future<ApplyOutcome?> apply(
    List<UciOperation> ops, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async => const ApplyOutcome(
    phase: ApplyPhase.confirmed,
    applied: UciChangeSet.empty(),
  );

  @override
  void refresh() {}

  @override
  Future<TravelmateOutcome?> follow(
    TravelmateTarget target, {
    Duration interval = Duration.zero,
    int polls = 0,
  }) async {
    await Future<void>.delayed(const Duration(seconds: 5));
    return outcome;
  }
}

Future<_Calls> _pump(
  WidgetTester tester, {
  TravelmateSetup setup = _setup,
  TravelmateStatus status = _onHotel,
  List<TravelmateNearby>? nearby,
  TravelmateOutcome? outcome,
}) async {
  // Tall enough for every row, wide enough for the test font.
  tester.view
    ..physicalSize = const Size(1800, 4200)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);

  final calls = _Calls();
  final found = nearby ?? [_nearby('Cafe', -60), _nearby('Hotel', -50)];
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appStateProvider.overrideWith((ref) => _Radios()),
        travelmateSetupProvider.overrideWith((ref) async => setup),
        travelmateStatusProvider.overrideWith((ref) async => status),
        travelmateNearbyProvider.overrideWith((ref) async => found),
        travelmateMutationsProvider.overrideWith(
          (ref) => _Mutations(ref, calls, outcome),
        ),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: ListView(children: const [TravelmatePanel(editable: true)]),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return calls;
}

/// Opens the menu of the saved network at [index], from the top.
Future<void> _openMenu(WidgetTester tester, int index) async {
  await tester.tap(find.byIcon(Icons.more_vert).at(index));
  await tester.pumpAndSettle();
}

/// Lets the reports that follow a change run out.
Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 10));
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  group('Android', () {
    setUp(() {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    });

    testWidgets('shows the connection, the saved networks and those nearby', (
      tester,
    ) async {
      await _pump(tester);

      expect(find.text('10.1.2.3'), findsOneWidget);
      expect(find.text('Connected • 2.4 GHz • -52 dBm'), findsOneWidget);
      expect(find.text('Off • 2.4 GHz'), findsOneWidget);
      expect(find.text('5 GHz'), findsOneWidget);
      // Hotel is saved, so only Cafe is new.
      expect(find.byType(WifiNetworkTile), findsOneWidget);
      expect(find.widgetWithText(WifiNetworkTile, 'Cafe'), findsOneWidget);
    });

    testWidgets('a saved network connects with a tap, and says how it ended', (
      tester,
    ) async {
      final calls = await _pump(
        tester,
        outcome: (
          result: TravelmateResult.refused,
          ssid: 'Hotel',
          stillOff: const [],
        ),
      );

      await tester.tap(find.text('Train'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(calls.connected, ['Train']);
      expect(find.text('Connecting to "Train"...'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.text('Connecting to "Train"...'), findsNothing);
      expect(find.textContaining('Check the password'), findsOneWidget);
      // It is an open one.
      expect(find.text('Change password'), findsNothing);
      await _finish(tester);
    });

    testWidgets('a refused password can be corrected right there', (
      tester,
    ) async {
      final calls = await _pump(
        tester,
        outcome: (
          result: TravelmateResult.refused,
          ssid: null,
          stillOff: const [],
        ),
      );
      await tester.tap(find.text('Lounge'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change password'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'short');
      await tester.pump();
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();
      expect(calls.passwords, [null]);

      await tester.enterText(find.byType(TextField), 'newsecret');
      await tester.pump();
      await tester.tap(find.text('Connect'));
      await tester.pump(const Duration(seconds: 1));
      expect(calls.connected, ['Lounge', 'Lounge']);
      expect(calls.passwords, [null, 'newsecret']);
      await _finish(tester);
    });

    testWidgets('only a network with a password has one to change', (
      tester,
    ) async {
      await _pump(tester);

      await _openMenu(tester, 1);
      expect(find.text('Forget'), findsOneWidget);
      expect(find.text('Change password'), findsNothing);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();

      await _openMenu(tester, 0);
      expect(find.text('Change password'), findsOneWidget);
    });

    testWidgets('says which networks are still off afterwards', (tester) async {
      await _pump(
        tester,
        outcome: (
          result: TravelmateResult.connected,
          ssid: 'Lounge',
          stillOff: const ['Hotel', 'Train'],
        ),
      );
      await tester.tap(find.text('Lounge'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.textContaining('Connected to “Lounge”'), findsOneWidget);
      expect(
        find.textContaining('Still turned off: Hotel, Train'),
        findsOneWidget,
      );
      await _finish(tester);
    });

    testWidgets('the network in use has nothing to connect to', (tester) async {
      final calls = await _pump(tester);

      await tester.tap(find.text('Connected • 2.4 GHz • -52 dBm'));
      await tester.pumpAndSettle();
      expect(calls.connected, isEmpty);
    });

    testWidgets('a nearby network opens the connect form', (tester) async {
      await _pump(tester);

      await tester.tap(find.text('Cafe'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(AdaptiveButton, 'Connect'), findsOneWidget);
    });

    testWidgets('forgetting a network asks first', (tester) async {
      final calls = await _pump(tester);

      await _openMenu(tester, 1);
      await tester.tap(find.text('Forget'));
      await tester.pumpAndSettle();
      expect(find.text('Forget “Train”?'), findsOneWidget);
      expect(calls.forgotten, isEmpty);

      await tester.tap(find.text('Forget'));
      await tester.pumpAndSettle();
      expect(calls.forgotten, ['Train']);
      await _finish(tester);
    });

    testWidgets('a new order is written once, with Save', (tester) async {
      final calls = await _pump(tester);
      expect(find.text('Save order'), findsNothing);

      await _openMenu(tester, 1);
      // Lounge, under it, is on another radio.
      expect(find.text('Move down'), findsNothing);
      await tester.tap(find.text('Move up'));
      await tester.pumpAndSettle();
      expect(calls.orders, isEmpty);
      final train = tester.getTopLeft(find.text('Train'));
      final lounge = tester.getTopLeft(find.text('Lounge'));
      expect(train.dy, lessThan(lounge.dy));

      await tester.tap(find.text('Save order'));
      await tester.pumpAndSettle();
      expect(calls.orders, [
        ['sta_train', 'sta_hotel', 'sta_lounge'],
      ]);
      expect(find.text('Save order'), findsNothing);
      await _finish(tester);
    });

    testWidgets('says what is needed while Travelmate is off or not set up', (
      tester,
    ) async {
      await _pump(
        tester,
        setup: const TravelmateSetup(uplinkInterface: 'trm_wwan'),
      );
      expect(find.textContaining('Turn Travelmate on'), findsOneWidget);
      expect(find.byType(WifiNetworkTile), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await _pump(tester, setup: const TravelmateSetup(enabled: true));
      expect(find.textContaining('interface wizard'), findsOneWidget);
      expect(find.byType(WifiNetworkTile), findsNothing);
    });
  });

  testWidgets('before iOS 26: grouped rows, with the menu as an action sheet', (
    tester,
  ) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    final calls = await _pump(tester);

    expect(find.text('SAVED NETWORKS'), findsOneWidget);
    expect(find.text('AVAILABLE NETWORKS'), findsOneWidget);
    final hotel = find.widgetWithText(AdaptiveListRow, 'Hotel');
    expect(tester.widget<AdaptiveListRow>(hotel).selected, isTrue);

    await tester.tap(
      find.descendant(
        of: find.widgetWithText(AdaptiveListRow, 'Lounge'),
        matching: find.byIcon(CupertinoIcons.ellipsis),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Move up'), findsNothing);
    await tester.tap(find.widgetWithText(CupertinoActionSheetAction, 'Forget'));
    await tester.pumpAndSettle();
    expect(find.text('Forget “Lounge”?'), findsOneWidget);
    expect(calls.forgotten, isEmpty);
  });
}
