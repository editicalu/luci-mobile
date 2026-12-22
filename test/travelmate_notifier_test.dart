import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/state/app_state.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/travelmate_notifier.dart';

class _Router extends MockApiService {
  _Router({this.installed = true, this.enabled = true, this.readError});

  final bool installed;
  final bool enabled;

  /// What reading the `travelmate` config fails with, if it does.
  final Object? readError;

  final List<String> reads = <String>[];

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
          },
          _ => <String, dynamic>{},
        },
      },
    ];
  }
}

Future<List<UciOperation>?> _plan(_Router router) {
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
  return container
      .read(travelmateMutationsProvider)
      .planJoin(radio: 'radio0', ssid: 'Cafe', encryption: 'none');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('plans an uplink where Travelmate manages the radio', () async {
    expect(await _plan(_Router()), hasLength(2));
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
}
