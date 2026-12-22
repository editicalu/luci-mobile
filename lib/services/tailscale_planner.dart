import 'dart:io' show InternetAddress, InternetAddressType;

import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/services/addon_planner.dart';

/// The writes behind the Tailscale page's own controls, which are not plain
/// switches of its form.
///
/// luci-app-tailscale-community keeps every setting in the `tailscale`
/// config's `settings` section. Its reload handler,
/// `/etc/init.d/tailscale-settings`, hands them to `tailscale set` whenever
/// an apply changes that config, so a write here takes effect through the
/// same rollback-protected apply as any other add-on's.
///
/// Pure, so the rules are testable without a router.
class TailscalePlanner {
  const TailscalePlanner._();

  static const String config = 'tailscale';
  static const String exitNodeOption = 'exit_node';
  static const String serviceOption = 'service_enabled';

  /// The exit node [settings] asks for: a peer's first Tailscale address,
  /// or empty for none.
  static String exitNode(AddonSection settings) =>
      settings.text(exitNodeOption);

  /// Whether [settings] wants the daemon running. The reload handler reads
  /// an absent option as on.
  static bool serviceEnabled(AddonSection settings) =>
      settings.flag(serviceOption, orElse: true);

  /// The operations that make [address] the exit node, or switch exit-node
  /// use off when it is empty.
  ///
  /// The value is the peer's first Tailscale address, as LuCI's page writes
  /// it; `tailscale set --exit-node` takes an address. "None" removes the
  /// option, as LuCI does, and the handler then clears the exit node.
  static List<UciOperation> planExitNode({
    required AddonSection settings,
    required String address,
  }) {
    final next = address.trim();
    if (next == exitNode(settings)) return const [];
    if (next.isEmpty) {
      return [
        UciRemove(config, section: settings.name, option: exitNodeOption),
      ];
    }
    return [
      UciSet(config, section: settings.name, values: {exitNodeOption: next}),
    ];
  }

  /// The operation that switches the daemon on or off.
  ///
  /// Only half of it: switching off also needs the stop request armed
  /// first, which `TailscaleMutations` does.
  static List<UciOperation> planService({
    required AddonSection settings,
    required bool enabled,
  }) => [
    UciSet(
      config,
      section: settings.name,
      values: {serviceOption: enabled ? '1' : '0'},
    ),
  ];

  /// Whether [address] - a session's `host`, `host:port`, `[v6]:port` or
  /// URL - reaches the router through Tailscale: an address in Tailscale's
  /// ranges, 100.64.0.0/10 and fd7a:115c:a1e0::/48, or a MagicDNS name.
  static bool isTailscaleAddress(String address) {
    var host = _host(address).toLowerCase();
    if (host.endsWith('.')) host = host.substring(0, host.length - 1);
    if (host.isEmpty) return false;
    if (host.endsWith('.ts.net')) return true;

    final ip = InternetAddress.tryParse(host);
    if (ip == null) return false;
    final b = ip.rawAddress;
    if (ip.type == InternetAddressType.IPv4) {
      return b[0] == 100 && (b[1] & 0xC0) == 64;
    }
    if (ip.type == InternetAddressType.IPv6) {
      const prefix = [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0];
      for (var i = 0; i < prefix.length; i++) {
        if (b[i] != prefix[i]) return false;
      }
      return true;
    }
    return false;
  }

  static String _host(String address) {
    var a = address.trim();
    if (!a.contains('://')) {
      // A bare IPv6 literal has to be bracketed to parse as an authority.
      if (!a.startsWith('[') && ':'.allMatches(a).length > 1) a = '[$a]';
      a = 'http://$a';
    }
    return Uri.tryParse(a)?.host ?? '';
  }
}
