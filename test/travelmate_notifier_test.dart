import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/travelmate_network.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/services/router_liveness_probe.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/travelmate_notifier.dart';

class _Router extends MockApiService {
  _Router({
    this.installed = true,
    this.enabled = true,
    this.readError,
    this.seen = const [],
  });

  final bool installed;
  final bool enabled;

  /// What reading the `travelmate` config fails with, if it does.
  final Object? readError;

  /// What following an attempt finds, poll by poll; the last one stays. A
  /// null is a router that does not answer.
  final List<_Seen?> seen;
  int _polls = 0;

  _Seen? get _now => seen[_polls.clamp(0, seen.length - 1)];

  @override
  Future<dynamic> call(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String method,
    Map<String, dynamic>? params,
    BuildContext? context,
  }) async {
    final now = _now!;
    if (object == 'luci-rpc') {
      return [
        0,
        {
          'radio0': {
            'interfaces': [
              {
                'section': 'sta',
                'config': {
                  'mode': 'sta',
                  'ssid': now.ssid,
                  'network': ['trm_wwan'],
                },
              },
            ],
          },
        },
      ];
    }
    _polls++;
    return [
      0,
      {
        'interface': [
          {'interface': 'trm_wwan', 'up': now.up},
        ],
      },
    ];
  }

  @override
  Future<List<String>> uciConfigs(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async => ['network', 'wireless', if (installed) 'travelmate'];

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    if (config == 'travelmate' && readError != null) throw readError!;
    if (seen.isNotEmpty && _now == null) {
      _polls++;
      throw Exception('timeout');
    }
    return [
      0,
      {
        'values': switch (config) {
          'travelmate' => {
            'global': {
              '.type': 'travelmate',
              'trm_enabled': enabled ? '1' : '0',
              'trm_iface': 'trm_wwan',
            },
            if (seen.isNotEmpty)
              'cafe': {
                '.type': 'uplink',
                'device': 'radio0',
                'ssid': 'Cafe',
                'enabled': _now!.off ? '0' : '1',
              },
          },
          _ => <String, dynamic>{},
        },
      },
    ];
  }
}

/// What the router shows while Travelmate connects to Cafe: the network its
/// station is set to, whether that is [up], and whether Travelmate has
/// switched Cafe [off].
typedef _Seen = ({String ssid, bool up, bool off});

/// Counts how often the dashboard's data is read again, and does not read it.
class _App extends AppState {
  _App(MockApiService router)
    : super.forTesting(apiService: router, authService: MockAuthService());

  int refreshes = 0;

  @override
  Future<void> fetchDashboardData({bool isRetryAfterFallback = false}) async {
    refreshes++;
  }
}

class _Reachable implements IRouterLivenessProbe {
  const _Reachable();

  @override
  Future<bool> isReachable(String hostWithPort, bool useHttps) async => true;
}

TravelmateMutations _mutations(MockApiService router, {_App? app}) {
  final container = ProviderContainer(
    overrides: [
      appStateProvider.overrideWith((ref) => app ?? _App(router)),
      uciChangesetServiceProvider.overrideWith(
        (ref) => UciChangesetService(
          router,
          probe: const _Reachable(),
          delay: (_) async {},
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container.read(travelmateMutationsProvider);
}

Future<TravelmateSwitch?> _plan(_Router router) {
  final mutations = _mutations(router);
  return mutations.planConnect(
    radio: 'radio0',
    ssid: 'Cafe',
    encryption: 'none',
  );
}

const TravelmateTarget _cafe = (radio: 'radio0', ssid: 'Cafe');

/// Follows an attempt to connect to Cafe through [seen].
Future<TravelmateOutcome?> _follow(List<_Seen?> seen) =>
    _mutations(_Router(seen: seen)).follow(_cafe, interval: Duration.zero);

const _Seen _oldNetwork = (ssid: 'Hotel', up: true, off: false);
const _Seen _joining = (ssid: 'Cafe', up: false, off: false);

/// A router with Travelmate, on Hotel, which is on the radio it tries first.
/// Lounge and Bar are on the other one, and Bar is off.
///
/// It keeps what is written to it, and picks its networks as Travelmate does.
class _TravelRouter extends MockApiService {
  _TravelRouter({this.prefersBetter = false, this.refuses});

  /// Whether Travelmate looks for a better network while one works.
  final bool prefersBetter;

  /// The network Travelmate cannot connect to, and gives up on.
  final String? refuses;

  /// How many changes the router refuses from now on.
  int refusals = 0;

  /// Whether it puts a change into effect all the same.
  bool lands = false;

  /// Whether it says what its radios are doing.
  bool answers = true;

  late final Map<String, Map<String, Map<String, dynamic>>> _configs = {
    'wireless': {
      'radio0': {'.type': 'wifi-device'},
      'radio1': {'.type': 'wifi-device'},
      for (final (name, radio, ssid) in _stations)
        name: {
          '.type': 'wifi-iface',
          'device': radio,
          'mode': 'sta',
          'network': 'trm_wwan',
          'ssid': ssid,
          'encryption': 'psk2',
          'disabled': name == 'hotel' ? '0' : '1',
        },
    },
    'travelmate': {
      'global': {
        '.type': 'travelmate',
        'trm_enabled': '1',
        'trm_iface': 'trm_wwan',
        'trm_proactive': prefersBetter ? '1' : '0',
      },
      for (final (name, radio, ssid) in _stations)
        'up_$name': {
          '.type': 'uplink',
          'device': radio,
          'ssid': ssid,
          'enabled': name == 'bar' ? '0' : '1',
        },
    },
  };

  static const _stations = [
    ('hotel', 'radio0', 'Hotel'),
    ('lounge', 'radio1', 'Lounge'),
    ('bar', 'radio1', 'Bar'),
  ];

  /// What is written but not in effect yet: config, section and options.
  final List<(String, String, Map<String, Object>)> staged = [];
  List<String>? _order;

  Map<String, dynamic> _section(String config, String name) =>
      _configs[config]![name]!;

  bool isOn(String station) =>
      _section('travelmate', 'up_$station')['enabled'] == '1';

  /// The network in use, after Travelmate's next run.
  String? run() {
    final wireless = _configs['wireless']!;
    String? inUse;
    for (final MapEntry(key: name, value: station) in wireless.entries) {
      if (station['disabled'] == '0') inUse = name;
    }
    if (inUse != null && !prefersBetter) return inUse;
    for (final radio in const ['radio0', 'radio1']) {
      for (final MapEntry(key: name, value: station) in wireless.entries) {
        if (station['device'] != radio || !isOn(name)) continue;
        if (station['ssid'] == refuses) {
          _section('travelmate', 'up_$name')['enabled'] = '0';
          continue;
        }
        if (inUse != null) wireless[inUse]!['disabled'] = '1';
        station['disabled'] = '0';
        return name;
      }
    }
    return inUse;
  }

  @override
  Future<List<String>> uciConfigs(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async => ['network', 'wireless', 'travelmate'];

  @override
  Future<dynamic> uciGetAll(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    final values = {
      for (final MapEntry(:key, :value) in _configs[config]!.entries)
        key: {...value},
    };
    // The router reads back what is only staged, too.
    for (final (target, section, options) in staged) {
      if (target == config) values[section]!.addAll(options);
    }
    return [
      0,
      {'values': values},
    ];
  }

  @override
  Future<dynamic> uciSet(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required String section,
    required Map<String, Object> values,
    BuildContext? context,
  }) async {
    staged.add((config, section, values));
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciOrder(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    required List<String> sections,
    BuildContext? context,
  }) async {
    _order = sections;
    return [0, 'success'];
  }

  @override
  Future<Map<String, List<List<String>>>> uciChanges(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    String? config,
    BuildContext? context,
  }) async {
    final rows = <String, List<List<String>>>{};
    for (final (target, section, options) in staged) {
      for (final MapEntry(:key, :value) in options.entries) {
        rows.putIfAbsent(target, () => []).add([
          'set',
          section,
          key,
          '$value',
        ]);
      }
    }
    return rows;
  }

  @override
  Future<dynamic> uciRevert(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String config,
    BuildContext? context,
  }) async {
    staged.removeWhere((change) => change.$1 == config);
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciApply(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required bool rollback,
    required int timeoutSeconds,
    BuildContext? context,
  }) async {
    final refused = refusals > 0;
    if (refused) refusals--;
    if (!refused || lands) {
      for (final (config, section, options) in staged) {
        _section(config, section).addAll(options);
      }
      staged.clear();
      if (_order case final order?) {
        final before = _configs['wireless']!;
        _configs['wireless'] = {for (final name in order) name: before[name]!};
      }
      _order = null;
    }
    if (refused) {
      throw const RpcException(object: 'uci', method: 'apply', status: 6);
    }
    return [0, 'success'];
  }

  @override
  Future<dynamic> uciConfirm(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    BuildContext? context,
  }) async => [0, 'success'];

  @override
  Future<dynamic> call(
    String ipAddress,
    String sysauth,
    bool useHttps, {
    required String object,
    required String method,
    Map<String, dynamic>? params,
    BuildContext? context,
  }) async {
    if (!answers) throw Exception('timeout');
    final name = run();
    final station = name == null ? null : _section('wireless', name);
    return [
      0,
      if (method == 'getWirelessDevices')
        {
          if (station != null)
            '${station['device']}': {
              'interfaces': [
                {
                  'config': {
                    'mode': 'sta',
                    'ssid': station['ssid'],
                    'network': ['trm_wwan'],
                  },
                },
              ],
            },
        }
      else
        {
          'interface': [
            {'interface': 'trm_wwan', 'up': station != null},
          ],
        },
    ];
  }
}

const TravelmateTarget _lounge = (radio: 'radio1', ssid: 'Lounge');
const TravelmateTarget _bar = (radio: 'radio1', ssid: 'Bar');

/// Has Travelmate switch to [target], and says whether the router took it.
Future<bool> _switchTo(
  TravelmateMutations mutations,
  TravelmateTarget target,
) async {
  final plan = await mutations.planConnectSaved(
    TravelmateNetwork(
      section: target.ssid.toLowerCase(),
      radio: target.radio,
      ssid: target.ssid,
    ),
  );
  final outcome = await mutations.connect(target, plan!);
  return outcome?.succeeded ?? false;
}

/// Waits for what goes on in the background.
Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('plans an uplink where Travelmate manages the radio', () async {
    expect((await _plan(_Router()))?.operations, hasLength(2));
  });

  // A router refuses a config that nothing on it grants access to, so this is
  // how every one without Travelmate answers.
  test('leaves the app to connect where Travelmate is not installed', () async {
    const denied = RpcException(object: 'uci', method: 'get', status: 6);
    final router = _Router(installed: false, readError: denied);
    expect(await _plan(router), isNull);
  });

  // The list of configs is made by reading them, and one read can fail.
  test('does not take a config missing from the list for an answer', () async {
    final missed = _Router(installed: false);
    expect((await _plan(missed))?.operations, hasLength(2));

    for (final error in [
      Exception('timeout'),
      // The session has ended.
      const RpcException(
        object: 'uci',
        method: 'get',
        detail: 'Access denied',
      ),
    ]) {
      await expectLater(
        _plan(_Router(installed: false, readError: error)),
        throwsA(same(error)),
      );
    }
  });

  test('leaves the app to connect where Travelmate is switched off', () async {
    expect(await _plan(_Router(enabled: false)), isNull);
  });

  // Reading it as "no Travelmate" would let the app connect directly, over
  // one of the networks the user saved.
  test('fails when the config is there but cannot be read', () async {
    const denied = RpcException(object: 'uci', method: 'get', status: 6);
    await expectLater(
      _plan(_Router(readError: denied)),
      throwsA(isA<RpcException>()),
    );
  });

  test('takes a config that is gone after all as not installed', () async {
    const gone = RpcException(object: 'uci', method: 'get', status: 4);
    expect(await _plan(_Router(readError: gone)), isNull);
  });

  group('following an attempt', () {
    // The old network is still up for a moment, and the router does not
    // answer while its radios restart.
    test('ends when the network is up', () async {
      final outcome = await _follow([
        _oldNetwork,
        null,
        _joining,
        (ssid: 'Cafe', up: true, off: false),
      ]);
      expect(outcome?.result, TravelmateResult.connected);
      expect(outcome?.ssid, 'Cafe');
      expect(outcome?.stillOff, isEmpty);
    });

    test('ends when Travelmate gives up on it', () async {
      final outcome = await _follow([
        _joining,
        (ssid: 'Hotel', up: true, off: true),
      ]);
      expect(outcome?.result, TravelmateResult.refused);
    });

    test('says which network Travelmate chose instead', () async {
      final outcome = await _follow([_joining, _oldNetwork]);
      expect(outcome?.result, TravelmateResult.other);
      expect(outcome?.ssid, 'Hotel');
    });

    test('ends undecided when nothing happens', () async {
      final outcome = await _follow([_joining]);
      expect(outcome?.result, TravelmateResult.pending);
    });

    test('ends for the one that takes its place', () async {
      final mutations = _mutations(_Router(seen: [_joining]));
      final first = mutations.follow(_cafe, interval: Duration.zero);
      final second = mutations.follow(_cafe, interval: Duration.zero);
      expect(await first, isNull);
      expect((await second)?.result, TravelmateResult.pending);
    });
  });

  group('the networks switched off to connect to another', () {
    test('are on again once it is connected, and Travelmate stays', () async {
      final router = _TravelRouter();
      final app = _App(router);
      final mutations = _mutations(router, app: app);

      expect(await _switchTo(mutations, _lounge), isTrue);
      expect(router.isOn('hotel'), isFalse);
      final outcome = await mutations.follow(_lounge, interval: Duration.zero);
      expect(outcome?.result, TravelmateResult.connected);
      expect(outcome?.stillOff, isEmpty);
      expect(router.isOn('hotel'), isTrue);
      expect(router.run(), 'lounge');
      // The station's interface is another one now.
      expect(app.refreshes, 1);
    });

    // Without this the router would be left without a network.
    test('are on again when connecting failed', () async {
      final router = _TravelRouter(refuses: 'Lounge');
      final mutations = _mutations(router);

      expect(await _switchTo(mutations, _lounge), isTrue);
      expect(router.run(), isNull);
      final outcome = await mutations.follow(_lounge, interval: Duration.zero);
      expect(outcome?.result, TravelmateResult.refused);
      expect(outcome?.stillOff, isEmpty);
      expect(router.run(), 'hotel');
    });

    test('stay off, and are named, when Travelmate prefers them', () async {
      final router = _TravelRouter(prefersBetter: true);
      final mutations = _mutations(router);

      expect(await _switchTo(mutations, _lounge), isTrue);
      final outcome = await mutations.follow(_lounge, interval: Duration.zero);
      expect(outcome?.result, TravelmateResult.connected);
      expect(outcome?.stillOff, ['Hotel']);
      expect(router.run(), 'lounge');
    });

    test('are tried again when the router does not take it', () async {
      final router = _TravelRouter();
      final mutations = _mutations(router);

      expect(await _switchTo(mutations, _lounge), isTrue);
      router.refusals = 2;
      final outcome = await mutations.follow(_lounge, interval: Duration.zero);
      expect(outcome?.stillOff, isEmpty);
      expect(router.isOn('hotel'), isTrue);
    });

    test('are named when the router keeps refusing', () async {
      final router = _TravelRouter();
      final mutations = _mutations(router);

      expect(await _switchTo(mutations, _lounge), isTrue);
      router.refusals = 100;
      final outcome = await mutations.follow(_lounge, interval: Duration.zero);
      expect(outcome?.result, TravelmateResult.connected);
      expect(outcome?.stillOff, ['Hotel']);
    });

    test('are left to the attempt that takes its place', () async {
      final router = _TravelRouter()..answers = false;
      final mutations = _mutations(router);

      expect(await _switchTo(mutations, _lounge), isTrue);
      final first = mutations.follow(
        _lounge,
        interval: const Duration(milliseconds: 10),
        polls: 1000,
      );
      expect(await _switchTo(mutations, _bar), isTrue);
      expect(await first, isNull);
      expect(router.isOn('hotel'), isFalse);

      router.answers = true;
      final outcome = await mutations.follow(_bar, interval: Duration.zero);
      expect(outcome?.result, TravelmateResult.connected);
      expect(router.isOn('hotel'), isTrue);
      expect(router.run(), 'bar');
    });

    // The router can put a change into effect and still not confirm it.
    test('are on again when the switch was not confirmed', () async {
      final router = _TravelRouter()
        ..refusals = 1
        ..lands = true;
      final mutations = _mutations(router);

      expect(await _switchTo(mutations, _lounge), isFalse);
      await _until(() => router.isOn('hotel'));
      expect(router.isOn('hotel'), isTrue);
    });
  });

  // The router reads back what was left staged, so a second try finds
  // everything in place.
  test('with nothing to write, says what a failure left behind', () async {
    final router = _TravelRouter();
    final mutations = _mutations(router);
    expect((await mutations.apply(const []))?.succeeded, isTrue);

    router.staged.add(('wireless', 'hotel', {'disabled': '1'}));
    final outcome = await mutations.apply(const []);
    expect(outcome?.succeeded, isFalse);
    expect(outcome?.stillStaged, {'wireless'});
  });
}
