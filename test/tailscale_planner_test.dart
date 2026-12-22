import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/models/tailscale_status.dart';
import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/services/addon_planner.dart';
import 'package:luci_mobile/services/tailscale_planner.dart';

/// `tailscale.get_status` as luci-app-tailscale-community's plugin
/// (`/usr/share/rpcd/ucode/tailscale.uc`) builds it from
/// `tailscale status --json`: peers keyed by node id, each one's addresses
/// joined with `<br>`, its short name cut from its MagicDNS name.
const _running = <String, dynamic>{
  'status': 'running',
  'version': '1.106.4-t0123456789-g0123456789',
  'TUNMode': true,
  'health': '',
  'ipv4': '100.101.102.103',
  'ipv6': 'fd7a:115c:a1e0::6565:6667',
  'domain_name': 'tail1234.ts.net',
  'peers': {
    'nAbC123CNTRL': {
      'ip': '100.90.1.2<br>fd7a:115c:a1e0::5a01:102',
      'hostname': 'home-nas',
      'ostype': 'linux',
      'online': true,
      'linkadress': '203.0.113.5:41641',
      'lastseen': '2026-12-21T10:00:00Z',
      'exit_node': true,
      'exit_node_option': true,
      'tx': 123456,
      'rx': 654321,
    },
    'nDeF456CNTRL': {
      'ip': '100.90.1.3<br>fd7a:115c:a1e0::5a01:103',
      'hostname': 'office-pc',
      'ostype': 'windows',
      'online': false,
      'linkadress': '',
      'lastseen': '2026-12-20T18:30:00Z',
      'exit_node': false,
      'exit_node_option': true,
      'tx': 0,
      'rx': 0,
    },
    'nGhI789CNTRL': {
      'ip': '100.90.1.4<br>fd7a:115c:a1e0::5a01:104',
      'hostname': 'phone',
      'ostype': 'android',
      'online': true,
      'linkadress': 'derp-ams',
      'lastseen': '',
      'exit_node': false,
      'exit_node_option': false,
      'tx': 10,
      'rx': 20,
    },
    // A node whose name the plugin could not cut.
    'nJkL000CNTRL': {
      'ip': '100.90.1.5',
      'hostname': '',
      'ostype': 'linux',
      'online': true,
      'linkadress': '198.51.100.7:41641',
      'lastseen': '',
      'exit_node': false,
      'exit_node_option': true,
      'tx': 0,
      'rx': 0,
    },
  },
};

AddonSection _settings([Map<String, Object> values = const {}]) =>
    AddonSection(name: 'settings', label: 'settings', values: values);

void main() {
  group('reading get_status', () {
    test('a running node', () {
      final status = TailscaleStatus.fromJson(_running);
      expect(status.state, TailscaleState.running);
      expect(status.address, '100.101.102.103');
      expect(status.tailnet, 'tail1234.ts.net');
      expect(status.exitNodeInUse?.hostname, 'home-nas');
    });

    test('exit-node candidates: only nodes that offer it, online first', () {
      final candidates = TailscaleStatus.fromJson(_running).exitNodeCandidates;
      final labels = [for (final p in candidates) p.label];
      expect(labels, ['100.90.1.5', 'home-nas', 'office-pc']);
      // What the community app writes as `exit_node`: the first address.
      final addresses = [for (final p in candidates) p.primaryAddress];
      expect(addresses, ['100.90.1.5', '100.90.1.2', '100.90.1.3']);
      expect([for (final p in candidates) p.online], [true, true, false]);
    });

    // What the plugin answers while the daemon is down: its defaults.
    test('a stopped daemon has no address and no peers', () {
      const reply = {
        'status': '',
        'version': '',
        'TUNMode': false,
        'health': '',
        'ipv4': 'Not running',
        'ipv6': '',
        'domain_name': '',
        'peers': <String, dynamic>{},
      };
      final status = TailscaleStatus.fromJson(reply);
      expect(status.state, TailscaleState.stopped);
      expect(status.address, isNull);
      expect(status.tailnet, isNull);
      expect(status.exitNodeCandidates, isEmpty);
      expect(status.exitNodeInUse, isNull);
    });

    test('a node that is not signed in', () {
      const reply = {
        'status': 'logout',
        'ipv4': 'No IP assigned',
        'peers': <dynamic>[],
      };
      final status = TailscaleStatus.fromJson(reply);
      expect(status.state, TailscaleState.needsLogin);
      expect(status.address, isNull);
      expect(status.peers, isEmpty);
    });

    test('the plugin without the daemon it drives', () {
      const reply = {'status': 'not_installed'};
      final status = TailscaleStatus.fromJson(reply);
      expect(status.state, TailscaleState.notInstalled);
    });
  });

  group('the exit node', () {
    test('picking one writes its address', () {
      final ops = TailscalePlanner.planExitNode(
        settings: _settings(),
        address: '100.90.1.2',
      );
      final op = ops.single as UciSet;
      expect(op.config, 'tailscale');
      expect(op.section, 'settings');
      expect(op.values, {'exit_node': '100.90.1.2'});
    });

    test('picking the one already chosen writes nothing', () {
      final ops = TailscalePlanner.planExitNode(
        settings: _settings(const {'exit_node': '100.90.1.2'}),
        address: '100.90.1.2',
      );
      expect(ops, isEmpty);
    });

    // As LuCI's page does it; the handler then clears the exit node.
    test('picking none removes the option', () {
      final ops = TailscalePlanner.planExitNode(
        settings: _settings(const {'exit_node': '100.90.1.2'}),
        address: '',
      );
      final op = ops.single as UciRemove;
      expect(op.config, 'tailscale');
      expect(op.section, 'settings');
      expect(op.option, 'exit_node');
    });

    // Removing an option that is not there is an error to rpcd.
    test('picking none when none is chosen writes nothing', () {
      final ops = TailscalePlanner.planExitNode(
        settings: _settings(),
        address: '',
      );
      expect(ops, isEmpty);
    });
  });

  group('switching Tailscale on and off', () {
    test('reads an absent option as on, as the reload handler does', () {
      final off = _settings(const {'service_enabled': '0'});
      expect(TailscalePlanner.serviceEnabled(_settings()), isTrue);
      expect(TailscalePlanner.serviceEnabled(off), isFalse);
    });

    test('writes service_enabled', () {
      final ops = TailscalePlanner.planService(
        settings: _settings(),
        enabled: false,
      );
      final op = ops.single as UciSet;
      expect(op.config, 'tailscale');
      expect(op.values, {'service_enabled': '0'});
    });
  });

  group('whether a session runs over Tailscale', () {
    test('addresses in its ranges and MagicDNS names do', () {
      const addresses = [
        '100.64.0.1',
        '100.101.102.103',
        '100.127.255.254',
        '100.101.102.103:8443',
        'router.tail1234.ts.net',
        'router.tail1234.ts.net:443',
        'https://router.tail1234.ts.net',
        'fd7a:115c:a1e0::6565:6667',
        '[fd7a:115c:a1e0::6565:6667]:443',
      ];
      for (final address in addresses) {
        final over = TailscalePlanner.isTailscaleAddress(address);
        expect(over, isTrue, reason: address);
      }
    });

    test('other addresses do not', () {
      const addresses = [
        '192.168.1.1',
        '100.63.255.255',
        '100.128.0.1',
        'openwrt.lan',
        'ts.net.example.com',
        'fd7a:115c:a1e1::1',
        '',
      ];
      for (final address in addresses) {
        final over = TailscalePlanner.isTailscaleAddress(address);
        expect(over, isFalse, reason: address);
      }
    });
  });
}
