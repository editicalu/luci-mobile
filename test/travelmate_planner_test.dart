import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/services/travelmate_planner.dart';

Map<String, dynamic> _travelmate({
  Map<String, dynamic> global = const {},
  Map<String, dynamic> uplinks = const {},
}) => {
  'global': {
    '.type': 'travelmate',
    '.name': 'global',
    'trm_enabled': '1',
    'trm_iface': 'trm_wwan',
    ...global,
  },
  ...uplinks,
};

/// A travel router serving its own network, with one hotel already saved.
final _wireless = <String, dynamic>{
  'radio0': {'.type': 'wifi-device', '.name': 'radio0', 'band': '2g'},
  'default_radio0': {
    '.type': 'wifi-iface',
    '.name': 'default_radio0',
    'device': 'radio0',
    'mode': 'ap',
    'ssid': 'Travel',
    'network': 'lan',
  },
  'trm_uplink2': {
    '.type': 'wifi-iface',
    '.name': 'trm_uplink2',
    'device': 'radio0',
    'mode': 'sta',
    'ssid': 'Hotel',
    'network': 'trm_wwan',
    'encryption': 'psk2+ccmp',
    'key': 'oldsecret',
    'disabled': '1',
  },
};

const _hotelUplink = {
  'cfg01': {
    '.type': 'uplink',
    '.name': 'cfg01',
    'enabled': '1',
    'device': 'radio0',
    'ssid': 'Hotel',
  },
};

List<UciOperation> _join(
  String ssid, {
  Map<String, dynamic>? wireless,
  Map<String, dynamic>? travelmate,
  String encryption = 'psk2',
  String key = 'oldsecret',
  String bssid = 'aa:bb:cc:00:00:01',
  bool hidden = false,
}) => TravelmatePlanner.planJoin(
  wireless: wireless ?? _wireless,
  travelmate: travelmate ?? _travelmate(uplinks: _hotelUplink),
  uplinkInterface: 'trm_wwan',
  radio: 'radio0',
  ssid: ssid,
  encryption: encryption,
  key: key,
  bssid: bssid,
  hidden: hidden,
);

void main() {
  group('which radios Travelmate manages', () {
    test('every radio, unless it is restricted to some', () {
      expect(
        TravelmatePlanner.uplinkInterface(_travelmate(), 'radio0'),
        'trm_wwan',
      );
      final only1 = _travelmate(global: {'trm_radio': 'radio1'});
      expect(TravelmatePlanner.uplinkInterface(only1, 'radio0'), isNull);
      expect(TravelmatePlanner.uplinkInterface(only1, 'radio1'), 'trm_wwan');
    });

    test('none while it is off, not set up or not installed', () {
      for (final config in [
        _travelmate(global: {'trm_enabled': '0'}),
        _travelmate(global: {'trm_iface': ''}),
        const <String, dynamic>{},
      ]) {
        expect(TravelmatePlanner.uplinkInterface(config, 'radio0'), isNull);
      }
    });
  });

  group('a network that is not saved yet', () {
    test('is added as a station and an enabled uplink', () {
      final ops = _join('Cafe', key: 'espresso1');
      expect(ops, hasLength(2));

      final station = ops[0] as UciAdd;
      expect(station.config, 'wireless');
      expect(station.type, 'wifi-iface');
      expect(station.values, {
        'device': 'radio0',
        'mode': 'sta',
        'network': 'trm_wwan',
        'ssid': 'Cafe',
        'encryption': 'psk2',
        'key': 'espresso1',
        'disabled': '1',
      });

      final uplink = ops[1] as UciAdd;
      expect(uplink.config, 'travelmate');
      expect(uplink.type, 'uplink');
      expect(uplink.name, isNull);
      expect(uplink.values, {
        'enabled': '1',
        'device': 'radio0',
        'ssid': 'Cafe',
      });
    });

    // Two wifi-iface sections exist, so the first name to try is 3.
    test('takes a section name that is free', () {
      expect((_join('Cafe').first as UciAdd).name, 'trm_uplink3');
      final taken = {
        ..._wireless,
        'trm_uplink4': {'.type': 'wifi-iface', 'mode': 'ap'},
      };
      expect(
        (_join('Cafe', wireless: taken).first as UciAdd).name,
        'trm_uplink5',
      );
    });

    test('has no key when it is open', () {
      final ops = _join('Cafe', encryption: 'none', key: '');
      expect((ops.first as UciAdd).values, isNot(contains('key')));
    });

    // Travelmate compares the BSSID too: one written to only one of the two
    // sections would leave the station without an uplink.
    test('is pinned to its access point, in both configs, when hidden', () {
      final ops = _join('Secret', hidden: true);
      for (final op in ops) {
        expect((op as UciAdd).values['bssid'], 'AA:BB:CC:00:00:01');
      }
    });

    test('gets the default VPN, when there is one', () {
      final ops = _join(
        'Cafe',
        travelmate: _travelmate(global: {'trm_stdvpniface': 'wg0'}),
      );
      final uplink = ops.last as UciAdd;
      expect(uplink.values['vpn'], '1');
      expect(uplink.values['vpniface'], 'wg0');
    });
  });

  group('a network that is already saved', () {
    test('needs nothing when nothing changed', () {
      expect(_join('Hotel'), isEmpty);
    });

    test('gets the new password, and keeps the rest', () {
      final op = _join('Hotel', key: 'newsecret').single as UciSet;
      expect(op.config, 'wireless');
      expect(op.section, 'trm_uplink2');
      expect(op.values, {'key': 'newsecret'});
    });

    test('loses its password when it has become open', () {
      final ops = _join('Hotel', encryption: 'none', key: '');
      expect((ops[0] as UciSet).values, {'encryption': 'none'});
      expect((ops[1] as UciRemove).option, 'key');
      expect(ops, hasLength(2));
    });

    // Travelmate disables an uplink after `trm_maxretry` failed attempts.
    test('is switched back on after Travelmate gave up on it', () {
      final ops = _join(
        'Hotel',
        travelmate: _travelmate(
          uplinks: {
            'cfg01': {..._hotelUplink['cfg01']!, 'enabled': '0'},
          },
        ),
      );
      final op = ops.single as UciSet;
      expect(op.config, 'travelmate');
      expect(op.section, 'cfg01');
      expect(op.values, {'enabled': '1'});
    });

    // What earlier versions of the app, or LuCI's own wireless page, leave
    // behind: a station on another interface, and no uplink for it.
    test('is adopted when it was joined without Travelmate', () {
      final ops = _join(
        'Hotel',
        travelmate: _travelmate(),
        wireless: {
          ..._wireless,
          'trm_uplink2': {
            ..._wireless['trm_uplink2'] as Map<String, dynamic>,
            'network': 'wwan',
          },
        },
      );
      expect((ops[0] as UciSet).values, {'network': 'trm_wwan'});
      expect((ops[1] as UciAdd).type, 'uplink');
      expect(ops, hasLength(2));
    });

    test('is another network when pinned to another access point', () {
      final pinned = {
        ..._wireless,
        'trm_uplink2': {
          ..._wireless['trm_uplink2'] as Map<String, dynamic>,
          'bssid': 'AA:BB:CC:00:00:99',
        },
      };
      expect(_join('Hotel', wireless: pinned).first, isA<UciAdd>());
    });
  });

  // Connecting directly reuses the radio's station section, which with
  // Travelmate is one of the user's saved networks.
  test('joining one network never writes to another', () {
    for (final op in _join('Cafe')) {
      expect(op, isA<UciAdd>());
    }
  });
}
