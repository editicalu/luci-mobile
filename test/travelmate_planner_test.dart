import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/travelmate_network.dart';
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
  test('saving one network never writes to another', () {
    for (final op in _join('Cafe')) {
      expect(op, isA<UciAdd>());
    }
  });

  group('the saved networks', () {
    test('are listed as Travelmate tries them: by radio, then in order', () {
      expect(_names(_networks()), ['Hotel', 'Train', 'Lounge']);
      final reversed = _networks(global: {'trm_revradio': '1'});
      expect(_names(reversed), ['Lounge', 'Hotel', 'Train']);
    });

    test('leave out radios it does not manage', () {
      expect(_names(_networks(global: {'trm_radio': 'radio1'})), ['Lounge']);
      expect(_networks(global: {'trm_enabled': '0'}), isEmpty);
    });

    test('say which are off, and which need a password', () {
      final networks = _networks();
      expect([for (final n in networks) n.enabled], [true, false, true]);
      expect([for (final n in networks) n.secured], [true, false, true]);
      expect([for (final n in networks) n.hasPassword], [true, false, true]);
    });

    test('of a company have no password of their own to change', () {
      final wireless = _travels();
      (wireless['sta_hotel'] as Map)['encryption'] = 'wpa2+ccmp';
      final hotel = TravelmatePlanner.networks(
        wireless: wireless,
        travelmate: _travelsTravelmate(),
      ).first;
      expect(hotel.secured, isTrue);
      expect(hotel.hasPassword, isFalse);
    });

    // Without one Travelmate switches the station off on its next run.
    test('are off without an uplink', () {
      final networks = TravelmatePlanner.networks(
        wireless: _travels(),
        travelmate: _travelmate(),
      );
      expect(networks.any((n) => n.enabled), isFalse);
    });
  });

  group('switching to a network', () {
    // The router is on Hotel, on radio0.
    test('puts it first and stops the one in use', () {
      final plan = _switch('Train');
      expect(plan.turnedOff, isEmpty);
      final [enable as UciSet, order as UciOrder, stop as UciSet] =
          plan.operations;
      expect(enable.config, 'travelmate');
      expect(enable.section, 'up_train');
      expect(enable.values, {'enabled': '1'});
      expect(order.config, 'wireless');
      expect(order.sections, [
        'radio0',
        'radio1',
        'default_radio0',
        'sta_train',
        'sta_hotel',
        'sta_lounge',
      ]);
      expect(stop.section, 'sta_hotel');
      expect(stop.values, {'disabled': '1'});
    });

    // Travelmate goes through the radios first, so the order alone would
    // bring it back to Hotel.
    test('on a later radio also switches off the one in use', () {
      final plan = _switch('Lounge');
      expect(_names(plan.turnedOff), ['Hotel']);
      final [stop as UciSet, off as UciSet] = plan.operations;
      expect(stop.section, 'sta_hotel');
      expect(stop.values, {'disabled': '1'});
      expect(off.config, 'travelmate');
      expect(off.section, 'up_hotel');
      expect(off.values, {'enabled': '0'});
    });

    // They would be next in line, in use or not.
    test('on a later radio switches off every network before it', () {
      for (final inUse in ['sta_hotel', 'none']) {
        final plan = _switch(
          'Lounge',
          wireless: _travels(inUse: inUse),
          travelmate: _travelsTravelmate(off: const {}),
        );
        expect(_names(plan.turnedOff), ['Hotel', 'Train']);
        final off = [
          for (final op in plan.operations.whereType<UciSet>())
            if (op.config == 'travelmate') op.section,
        ];
        expect(off, ['up_hotel', 'up_train']);
      }
    });

    // Travelmate comes to it first by itself, and has the other one to fall
    // back on.
    test('on an earlier radio leaves the one in use switched on', () {
      final cases = [
        ('Hotel', 'sta_lounge', _travelsTravelmate()),
        (
          'Lounge',
          'sta_hotel',
          _travelsTravelmate(global: {'trm_revradio': '1'}),
        ),
      ];
      for (final (ssid, inUse, travelmate) in cases) {
        final plan = _switch(
          ssid,
          wireless: _travels(inUse: inUse),
          travelmate: travelmate,
        );
        expect(plan.turnedOff, isEmpty);
        final stop = plan.operations.single as UciSet;
        expect(stop.config, 'wireless');
        expect(stop.section, inUse);
      }
    });

    test('with a new password writes that too, in use or not', () {
      final inUse = _switch('Hotel', password: 'newsecret');
      final key = inUse.operations.single as UciSet;
      expect(key.section, 'sta_hotel');
      expect(key.values, {'key': 'newsecret'});

      final other = _switch('Lounge', password: 'newsecret');
      final first = other.operations.first as UciSet;
      expect(first.section, 'sta_lounge');
      expect(first.values, {'key': 'newsecret'});
      expect(other.operations, hasLength(3));
    });

    test('that is in use already takes nothing', () {
      expect(_switch('Hotel').operations, isEmpty);
    });

    test('that is first already only stops the one in use', () {
      final wireless = _travels(inUse: 'sta_train');
      final plan = _switch('Hotel', wireless: wireless);
      final stop = plan.operations.single as UciSet;
      expect(stop.section, 'sta_train');
      expect(stop.values, {'disabled': '1'});
    });

    test('that is no longer saved cannot be planned', () {
      final wireless = _travels()..remove('sta_train');
      final train = _networks().firstWhere((n) => n.ssid == 'Train');
      expect(
        TravelmatePlanner.planConnectSaved(
          train,
          wireless: wireless,
          travelmate: _travelsTravelmate(),
        ),
        isNull,
      );
    });

    test('that is new saves it first, ahead of the others', () {
      final plan = TravelmatePlanner.planConnect(
        wireless: _travels(),
        travelmate: _travelsTravelmate(),
        uplinkInterface: 'trm_wwan',
        radio: 'radio0',
        ssid: 'Cafe',
        encryption: 'psk2',
        key: 'espresso1',
      );
      final [
        station as UciAdd,
        uplink as UciAdd,
        order as UciOrder,
        stop as UciSet,
      ] = plan.operations;
      expect(uplink.values['ssid'], 'Cafe');
      expect(order.sections, hasLength(_travels().length + 1));
      expect(
        order.sections.indexOf(station.name!),
        order.sections.indexOf('sta_hotel') - 1,
      );
      expect(stop.section, 'sta_hotel');
    });

    test('that is the first one ever only saves it', () {
      final wireless = _travels();
      wireless.removeWhere((name, _) => name.startsWith('sta_'));
      final plan = TravelmatePlanner.planConnect(
        wireless: wireless,
        travelmate: _travelmate(),
        uplinkInterface: 'trm_wwan',
        radio: 'radio0',
        ssid: 'Cafe',
        encryption: 'none',
      );
      expect(plan.operations, hasLength(2));
      expect(plan.operations, everyElement(isA<UciAdd>()));
    });
  });

  group('switching networks on again', () {
    ({List<UciOperation> operations, List<TravelmateNetwork> stayOff}) again({
      Map<String, dynamic>? travelmate,
      String? connectedOn = 'radio1',
    }) => TravelmatePlanner.planSwitchOn(
      _networks().where((n) => n.radio == 'radio0'),
      wireless: _travels(inUse: 'sta_lounge'),
      travelmate: travelmate ?? _travelsTravelmate(off: {'Hotel', 'Train'}),
      connectedOn: connectedOn,
    );

    test('does so for those that are still off', () {
      expect(again().operations, hasLength(2));
      final plan = again(travelmate: _travelsTravelmate(off: {'Hotel'}));
      final on = plan.operations.single as UciSet;
      expect(on.config, 'travelmate');
      expect(on.section, 'up_hotel');
      expect(on.values, {'enabled': '1'});
      expect(plan.stayOff, isEmpty);
    });

    test('leaves out one that was forgotten since', () {
      final travelmate = _travelsTravelmate(off: {'Hotel', 'Train'})
        ..remove('up_hotel');
      final on = again(travelmate: travelmate).operations.single as UciSet;
      expect(on.section, 'up_train');
    });

    // Travelmate would leave the network just chosen for one of them.
    test('keeps those off that it prefers over the one in use', () {
      final travelmate = _travelsTravelmate(
        global: {'trm_proactive': '1'},
        off: {'Hotel', 'Train'},
      );
      final plan = again(travelmate: travelmate);
      expect(plan.operations, isEmpty);
      expect(_names(plan.stayOff), ['Hotel', 'Train']);
      // Nothing to keep when connecting failed.
      final failed = again(travelmate: travelmate, connectedOn: null);
      expect(failed.operations, hasLength(2));
      expect(failed.stayOff, isEmpty);
    });
  });

  group('forgetting a network', () {
    List<UciOperation> forget(
      String ssid, {
      Map<String, dynamic>? wireless,
      Map<String, dynamic> global = const {},
    }) => TravelmatePlanner.planForget(
      _networks().firstWhere((n) => n.ssid == ssid),
      wireless: wireless ?? _travels(),
      travelmate: _travelsTravelmate(global: global),
    );

    test('removes its station and its uplink', () {
      final [station as UciRemove, uplink as UciRemove] = forget('Hotel');
      expect(station.config, 'wireless');
      expect(station.section, 'sta_hotel');
      expect(station.option, isNull);
      expect(uplink.config, 'travelmate');
      expect(uplink.section, 'up_hotel');
    });

    test('keeps an uplink another station still uses', () {
      final wireless = _travels();
      wireless['copy'] = {...wireless['sta_hotel'] as Map<String, dynamic>};
      final station = forget('Hotel', wireless: wireless).single as UciRemove;
      expect(station.section, 'sta_hotel');
    });

    // Train was added by Travelmate itself, which counts those.
    test('makes room for another network added by itself', () {
      final ops = forget('Train', global: {'trm_autoaddcnt': '3'});
      final count = ops.whereType<UciSet>().single;
      expect(count.section, 'global');
      expect(count.values, {'trm_autoaddcnt': '2'});
    });
  });

  group('reordering', () {
    test('trades the places of stations on one radio only', () {
      const wanted = ['sta_train', 'sta_hotel', 'sta_lounge'];
      final ops = TravelmatePlanner.planOrder(wanted, wireless: _travels());
      final order = ops.single as UciOrder;
      expect(order.sections, [
        'radio0',
        'radio1',
        'default_radio0',
        'sta_train',
        'sta_lounge',
        'sta_hotel',
      ]);
    });

    test('takes nothing when the order is the same', () {
      final sections = [for (final n in _networks()) n.section];
      expect(
        TravelmatePlanner.planOrder(sections, wireless: _travels()),
        isEmpty,
      );
    });
  });

  test('a network Travelmate gave up on is recognised', () {
    final travelmate = _travelsTravelmate();
    bool off(String ssid) => TravelmatePlanner.isSwitchedOff(
      travelmate,
      radio: 'radio0',
      ssid: ssid,
    );
    expect(off('Train'), isTrue);
    expect(off('Hotel'), isFalse);
    expect(off('Never saved'), isFalse);
  });

  group('the uplink status', () {
    Map<String, dynamic> devices({
      Object? signal,
      bool disabled = false,
      String? bssid,
    }) => {
      'radio0': {
        'interfaces': [
          {
            'section': 'default_radio0',
            'config': {
              'mode': 'ap',
              'ssid': 'Travel',
              'network': ['lan'],
            },
          },
          {
            // How the router names a section that has no name.
            'section': '@wifi-iface[1]',
            'config': {
              'mode': 'sta',
              'ssid': 'Hotel',
              'bssid': ?bssid,
              'network': ['trm_wwan'],
              'disabled': disabled,
            },
            'iwinfo': {'signal': signal},
          },
        ],
      },
    };

    TravelmateStatus status(Map<String, dynamic> devices, {required bool up}) =>
        TravelmateStatus.parse(
          wirelessDevices: devices,
          interfaceDump: {
            'interface': [
              {'interface': 'lan', 'up': true},
              {
                'interface': 'trm_wwan',
                'up': up,
                'ipv4-address': [
                  if (up) {'address': '10.1.2.3', 'mask': 24},
                ],
              },
            ],
          },
          uplinkInterface: 'trm_wwan',
        );

    test('is connected once the interface is up', () {
      final now = status(devices(signal: -55), up: true);
      expect(now.connected, isTrue);
      expect(now.radio, 'radio0');
      expect(now.ssid, 'Hotel');
      expect(now.signal, -55);
      expect(now.address, '10.1.2.3');
    });

    test('tells which saved network it is about, whatever its section', () {
      final now = status(devices(signal: -55), up: true);
      final used = _networks().where((n) => n.isUsedIn(now));
      expect(_names(used.toList()), ['Hotel']);

      const pinned = TravelmateNetwork(
        section: 'cfg0a1b2c',
        radio: 'radio0',
        ssid: 'Hotel',
        bssid: 'AA:BB:CC:00:00:01',
      );
      expect(pinned.isUsedIn(now), isFalse);
      final there = devices(signal: -55, bssid: 'aa:bb:cc:00:00:01');
      expect(pinned.isUsedIn(status(there, up: true)), isTrue);
    });

    test('is still connecting while it is not', () {
      final now = status(devices(signal: 0), up: false);
      expect(now.connected, isFalse);
      expect(now.ssid, 'Hotel');
      expect(now.signal, isNull);
      expect(now.address, isNull);
    });

    test('is nothing without a station', () {
      final now = status(devices(disabled: true), up: false);
      expect(now.connected, isFalse);
      expect(now.ssid, isNull);
    });
  });
}

/// A travel router with three saved networks, on [inUse] now: Hotel and
/// Train on radio0, with Lounge, on radio1, between them.
Map<String, dynamic> _travels({String inUse = 'sta_hotel'}) {
  Map<String, dynamic> station(
    String section,
    String radio,
    String ssid, {
    String encryption = 'psk2',
  }) => {
    '.type': 'wifi-iface',
    'device': radio,
    'mode': 'sta',
    'network': 'trm_wwan',
    'ssid': ssid,
    'encryption': encryption,
    'disabled': section == inUse ? '0' : '1',
  };
  return {
    'radio0': {'.type': 'wifi-device'},
    'radio1': {'.type': 'wifi-device'},
    'default_radio0': {
      '.type': 'wifi-iface',
      'device': 'radio0',
      'mode': 'ap',
      'network': 'lan',
      'ssid': 'Travel',
    },
    'sta_hotel': station('sta_hotel', 'radio0', 'Hotel'),
    'sta_lounge': station('sta_lounge', 'radio1', 'Lounge'),
    'sta_train': station('sta_train', 'radio0', 'Train', encryption: 'none'),
  };
}

/// Travelmate's side of [_travels]. It has given up on Train, or on the
/// networks in [off].
Map<String, dynamic> _travelsTravelmate({
  Map<String, dynamic> global = const {},
  Set<String> off = const {'Train'},
}) => _travelmate(
  global: global,
  uplinks: {
    for (final (section, radio, ssid) in const [
      ('up_hotel', 'radio0', 'Hotel'),
      ('up_lounge', 'radio1', 'Lounge'),
      ('up_train', 'radio0', 'Train'),
    ])
      section: {
        '.type': 'uplink',
        'device': radio,
        'ssid': ssid,
        'enabled': off.contains(ssid) ? '0' : '1',
        if (ssid == 'Train') 'opensta': '1',
      },
  },
);

List<TravelmateNetwork> _networks({Map<String, dynamic> global = const {}}) =>
    TravelmatePlanner.networks(
      wireless: _travels(),
      travelmate: _travelsTravelmate(global: global),
    );

List<String> _names(List<TravelmateNetwork> networks) => [
  for (final network in networks) network.ssid,
];

TravelmateSwitch _switch(
  String ssid, {
  Map<String, dynamic>? wireless,
  Map<String, dynamic>? travelmate,
  String? password,
}) => TravelmatePlanner.planConnectSaved(
  _networks().firstWhere((n) => n.ssid == ssid),
  wireless: wireless ?? _travels(),
  travelmate: travelmate ?? _travelsTravelmate(),
  password: password,
)!;
