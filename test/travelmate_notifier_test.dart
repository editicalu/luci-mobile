import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/travelmate_network.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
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

  final List<String> reads = <String>[];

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
    reads.add(config);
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

TravelmateMutations _mutations(_Router router) {
  final container = ProviderContainer(
    overrides: [
      appStateProvider.overrideWith(
        (ref) => AppState.forTesting(
          apiService: router,
          authService: MockAuthService(),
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

/// Follows an attempt to connect to Cafe through [seen].
Future<TravelmateOutcome?> _follow(
  List<_Seen?> seen, {
  bool Function()? stopped,
}) {
  final mutations = _mutations(_Router(seen: seen));
  return mutations.follow(
    (radio: 'radio0', ssid: 'Cafe'),
    stopped: stopped ?? () => false,
    interval: Duration.zero,
  );
}

const _Seen _oldNetwork = (ssid: 'Hotel', up: true, off: false);
const _Seen _joining = (ssid: 'Cafe', up: false, off: false);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('plans an uplink where Travelmate manages the radio', () async {
    expect((await _plan(_Router()))?.operations, hasLength(2));
  });

  test('leaves the app to connect where Travelmate is not installed, '
      'without asking the router for its config', () async {
    final router = _Router(installed: false);
    expect(await _plan(router), isNull);
    expect(router.reads, isNot(contains('travelmate')));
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
      expect(outcome, (result: TravelmateResult.connected, ssid: 'Cafe'));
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
      expect(outcome, (result: TravelmateResult.other, ssid: 'Hotel'));
    });

    test('ends undecided when nothing happens', () async {
      final outcome = await _follow([_joining]);
      expect(outcome?.result, TravelmateResult.pending);
    });

    test('stops when nobody waits for it', () async {
      expect(await _follow([_joining], stopped: () => true), isNull);
    });
  });
}
