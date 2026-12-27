import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoActionSheet, CupertinoActionSheetAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luci_mobile/main.dart';
import 'package:luci_mobile/models/travelmate_network.dart';
import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/models/wifi_scan_result.dart';
import 'package:luci_mobile/screens/wifi_scan_screen.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/travelmate_notifier.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:material_ui/material_ui.dart';

/// An app state whose router has a 2.4 GHz radio serving "Home" and a
/// 5 GHz one serving nothing yet.
class _TwoRadios extends AppState {
  _TwoRadios({this.onlyHidden = false})
    : super.forTesting(
        apiService: MockApiService(),
        authService: MockAuthService(),
      );

  @override
  List<Map<String, String>> getAvailableRadioDevices() => [
    {
      'radioName': 'radio0',
      'band': '2.4 GHz',
      'ssid': 'Home',
      'ifname': 'phy0-ap0',
    },
    {'radioName': 'radio1', 'band': '5 GHz', 'ssid': '', 'ifname': 'phy1-ap0'},
  ];

  /// Whether a scan finds only the hidden network.
  final bool onlyHidden;

  /// The networks the app was asked to connect to by itself.
  final List<String> connectedTo = <String>[];

  @override
  Future<bool> connectToWirelessNetwork({
    required String radioDevice,
    required String ssid,
    required String encryption,
    String password = '',
    String? bssid,
    BuildContext? context,
  }) async {
    connectedTo.add(ssid);
    return true;
  }

  /// A secured network, an open one and a hidden one.
  @override
  Future<List<WifiScanResult>> scanWirelessNetworks({
    required String device,
    BuildContext? context,
  }) async => [
    for (final (ssid, signal, encrypted) in [
      if (!onlyHidden) ('Neighbor', -45, true),
      if (!onlyHidden) ('Cafe', -62, false),
      ('', -80, true),
    ])
      WifiScanResult.fromJson({
        'ssid': ssid,
        'bssid': 'AA:BB:CC:11:22:${signal.abs()}',
        'mode': 'Master',
        'channel': 6,
        'signal': signal,
        'quality': 50,
        'quality_max': 70,
        'encryption': {
          'enabled': encrypted,
          'description': encrypted ? 'WPA2 PSK (CCMP)' : 'None',
          'wep': false,
          'wpa': encrypted ? 2 : 0,
          'auth_suites': encrypted ? ['PSK'] : <String>[],
          'pair_ciphers': encrypted ? ['CCMP'] : <String>[],
          'group_ciphers': encrypted ? ['CCMP'] : <String>[],
        },
      }),
  ];
}

/// Travelmate's answer to a join: [plan], and how applying it ends.
class _Travelmate extends TravelmateMutations {
  _Travelmate(
    super.ref, {
    this.plan,
    this.phase = ApplyPhase.confirmed,
    this.outcome,
  });

  final TravelmateSwitch? plan;
  final ApplyPhase phase;

  /// How connecting ends, a while later.
  final TravelmateOutcome? outcome;

  @override
  Future<TravelmateSwitch?> planConnect({
    required String radio,
    required String ssid,
    required String encryption,
    String key = '',
    String bssid = '',
    bool hidden = false,
  }) async => plan;

  @override
  Future<ApplyOutcome?> connect(
    TravelmateTarget target,
    TravelmateSwitch plan, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async => ApplyOutcome(phase: phase, applied: const UciChangeSet.empty());

  @override
  Future<TravelmateOutcome?> follow(
    TravelmateTarget target, {
    Duration interval = Duration.zero,
    int polls = 0,
  }) async {
    if (outcome == null) return null;
    await Future<void>.delayed(const Duration(minutes: 1));
    return outcome;
  }
}

const _uplink = TravelmateSwitch(
  _operations,
  turnedOff: [
    TravelmateNetwork(section: 'sta', radio: 'radio0', ssid: 'Hotel'),
  ],
);

const _operations = [
  UciAdd('travelmate', type: 'uplink', values: {'ssid': 'Cafe'}),
];

/// Scans, opens the open network "Cafe" and connects to it.
Future<_TwoRadios> _joinCafe(
  WidgetTester tester,
  TravelmateMutations Function(Ref ref) travelmate,
) async {
  PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
  final appState = await _pumpScanner(tester, travelmate: travelmate);
  await tester.tap(find.text('Scan Networks'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Cafe'));
  await tester.pumpAndSettle();
  await tester.tap(find.widgetWithText(AdaptiveButton, 'Connect'));
  await tester.pumpAndSettle();
  return appState;
}

Future<_TwoRadios> _pumpScanner(
  WidgetTester tester, {
  bool onlyHidden = false,
  TravelmateMutations Function(Ref ref)? travelmate,
}) async {
  // Wide enough for the test font.
  tester.view
    ..physicalSize = const Size(1800, 2400)
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final appState = _TwoRadios(onlyHidden: onlyHidden);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appStateProvider.overrideWith((ref) => appState),
        if (travelmate != null)
          travelmateMutationsProvider.overrideWith(travelmate),
      ],
      child: const MaterialApp(home: WifiScanScreen()),
    ),
  );
  await tester.pumpAndSettle();
  return appState;
}

void main() {
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  testWidgets('Android: the Material dropdown', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
    await _pumpScanner(tester);

    expect(find.byType(DropdownButton<String>), findsOneWidget);
    expect(find.byType(AdaptiveFormPicker<String>), findsNothing);
  });

  testWidgets('before iOS 26: a picker row, each radio with the network it '
      'serves', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpScanner(tester);

    expect(find.byType(DropdownButton<String>), findsNothing);
    final picker = find.byType(AdaptiveFormPicker<String>);
    expect(
      find.descendant(of: picker, matching: find.text('Radio')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: picker, matching: find.text('radio0 (2.4 GHz)')),
      findsOneWidget,
    );

    await tester.tap(picker);
    await tester.pumpAndSettle();
    final sheet = find.byType(CupertinoActionSheet);
    expect(
      find.descendant(of: sheet, matching: find.text('Home')),
      findsOneWidget,
    );
    await tester.tap(
      find.widgetWithText(CupertinoActionSheetAction, 'radio1 (5 GHz)'),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: picker, matching: find.text('radio1 (5 GHz)')),
      findsOneWidget,
    );
  });

  testWidgets('before iOS 26: the networks found as grouped rows, as iOS '
      'lists Wi-Fi networks, each opening the connect form', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpScanner(tester);

    await tester.tap(find.text('Scan Networks'));
    await tester.pumpAndSettle();

    expect(find.byType(Card), findsNothing);
    expect(find.text('AVAILABLE NETWORKS'), findsOneWidget);
    expect(find.text('3 found'), findsOneWidget);
    expect(find.text('HIDDEN NETWORKS'), findsOneWidget);
    final cafe = find.widgetWithText(AdaptiveListRow, 'Cafe');
    expect(
      find.descendant(of: cafe, matching: find.text('Open')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.widgetWithText(AdaptiveListRow, 'Neighbor'),
        matching: find.text('WPA2'),
      ),
      findsOneWidget,
    );

    await tester.tap(cafe);
    await tester.pumpAndSettle();
    // The connect form for the network tapped.
    expect(
      tester.widget<AdaptiveFormSheet>(find.byType(AdaptiveFormSheet)).title,
      'Cafe',
    );
  });

  testWidgets('before iOS 26: when every network found is hidden, no empty '
      'Available Networks group', (tester) async {
    PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 25;
    await _pumpScanner(tester, onlyHidden: true);

    await tester.tap(find.text('Scan Networks'));
    await tester.pumpAndSettle();

    expect(find.text('AVAILABLE NETWORKS'), findsNothing);
    expect(find.text('HIDDEN NETWORKS'), findsOneWidget);
    expect(find.byType(AdaptiveFormSection), findsOneWidget);
    expect(find.text('1 found'), findsOneWidget);
  });

  testWidgets('a network joined on a Travelmate router is left for Travelmate '
      'to connect to', (tester) async {
    final appState = await _joinCafe(
      tester,
      (ref) => _Travelmate(ref, plan: _uplink),
    );

    expect(appState.connectedTo, isEmpty);
    expect(
      find.textContaining('Travelmate is connecting to “Cafe”'),
      findsOneWidget,
    );
    // The network in use was on another radio, and is off meanwhile.
    expect(
      find.textContaining('Turned off while it connects: Hotel'),
      findsOneWidget,
    );
    expect(find.widgetWithText(AdaptiveButton, 'Connect'), findsNothing);
  });

  testWidgets('the scanner says how Travelmate got on', (tester) async {
    await _joinCafe(
      tester,
      (ref) => _Travelmate(
        ref,
        plan: _uplink,
        outcome: (
          result: TravelmateResult.refused,
          ssid: null,
          stillOff: const [],
        ),
      ),
    );
    await tester.pump(const Duration(minutes: 1));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Could not connect to “Cafe”'),
      findsOneWidget,
    );
  });

  testWidgets('an uplink the router did not take keeps the form open and '
      'says why', (tester) async {
    final appState = await _joinCafe(
      tester,
      (ref) => _Travelmate(ref, plan: _uplink, phase: ApplyPhase.failed),
    );

    expect(appState.connectedTo, isEmpty);
    expect(find.textContaining('Travelmate is connecting'), findsNothing);
    expect(find.widgetWithText(AdaptiveButton, 'Connect'), findsOneWidget);
  });

  testWidgets('without Travelmate the app connects by itself', (tester) async {
    final appState = await _joinCafe(tester, _Travelmate.new);

    expect(appState.connectedTo, ['Cafe']);
  });
}
