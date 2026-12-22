import 'package:flutter/foundation.dart';

/// Where Tailscale is, as luci-app-tailscale-community reports it.
enum TailscaleState {
  /// Connected to its tailnet.
  running,

  /// Up, but not signed in to a tailnet.
  needsLogin,

  /// The daemon is not answering, or is connected to nothing.
  stopped,

  /// The plugin is there but the `tailscale` binary is not.
  notInstalled,
}

/// One other node of the tailnet.
@immutable
class TailscalePeer {
  const TailscalePeer({
    required this.id,
    required this.hostname,
    required this.addresses,
    required this.online,
    required this.exitNode,
    required this.exitNodeOption,
  });

  /// Its node id, which the plugin keys its peers by.
  final String id;

  /// Its short name, empty when the plugin had none to give.
  final String hostname;

  /// Its Tailscale addresses, IPv4 first, as `tailscale status` lists them.
  final List<String> addresses;

  final bool online;

  /// Whether it carries this router's internet traffic right now.
  final bool exitNode;

  /// Whether it offers itself as an exit node.
  final bool exitNodeOption;

  /// What luci-app-tailscale-community writes to `exit_node` to choose this
  /// node: its first address.
  String? get primaryAddress => addresses.isEmpty ? null : addresses.first;

  /// What to call it: its name, or its address when it has none.
  String get label => hostname.isNotEmpty ? hostname : (primaryAddress ?? id);
}

/// The reply of `tailscale.get_status`.
///
/// The plugin (`/usr/share/rpcd/ucode/tailscale.uc`) runs
/// `tailscale status --json` and reshapes it by hand: `status` is `running`,
/// `logout`, `not_installed`, or empty when the daemon does not answer;
/// `ipv4` is the node's first Tailscale address or a sentence saying there
/// is none; `peers` is an object keyed by node id, each peer's `ip` its
/// addresses joined with `<br>`. Read defensively, because it is the
/// output of a shell-out, reshaped by a script that has changed between
/// releases.
@immutable
class TailscaleStatus {
  const TailscaleStatus({
    required this.state,
    this.address,
    this.tailnet,
    this.peers = const [],
  });

  factory TailscaleStatus.fromJson(Map<String, dynamic> json) {
    final peers = <TailscalePeer>[];
    final raw = json['peers'];
    // An empty ucode object can arrive as an empty array.
    final entries = raw is Map
        ? raw.entries.map((e) => (e.key.toString(), e.value))
        : const <(String, Object?)>[];
    for (final (id, value) in entries) {
      if (value is! Map) continue;
      final addresses = _addresses(value['ip']);
      peers.add(
        TailscalePeer(
          id: id,
          hostname: _text(value['hostname']) ?? '',
          addresses: addresses,
          online: _flag(value['online']),
          exitNode: _flag(value['exit_node']),
          exitNodeOption: _flag(value['exit_node_option']),
        ),
      );
    }

    return TailscaleStatus(
      state: switch (_text(json['status'])) {
        'running' => TailscaleState.running,
        'logout' => TailscaleState.needsLogin,
        'not_installed' => TailscaleState.notInstalled,
        _ => TailscaleState.stopped,
      },
      address: _address(json['ipv4']),
      tailnet: _text(json['domain_name']),
      peers: peers,
    );
  }

  final TailscaleState state;

  /// This router's IPv4 Tailscale address, or null when it has none.
  final String? address;

  /// The tailnet's name, or null when it was not reported.
  final String? tailnet;

  final List<TailscalePeer> peers;

  /// The nodes that can be picked as an exit node: online ones first, then
  /// by name. Offline ones stay listed, as LuCI lists them, so a node that
  /// is asleep can still be chosen for when it wakes.
  List<TailscalePeer> get exitNodeCandidates {
    final out = [
      for (final p in peers)
        if (p.exitNodeOption && p.primaryAddress != null) p,
    ];
    out.sort((a, b) {
      if (a.online != b.online) return a.online ? -1 : 1;
      return a.label.toLowerCase().compareTo(b.label.toLowerCase());
    });
    return out;
  }

  /// The node this router's traffic goes through now, if any.
  TailscalePeer? get exitNodeInUse {
    for (final p in peers) {
      if (p.exitNode) return p;
    }
    return null;
  }

  /// The peer at [address], if the tailnet has one.
  TailscalePeer? peerAt(String address) {
    for (final p in peers) {
      if (p.addresses.contains(address)) return p;
    }
    return null;
  }

  static String? _text(Object? v) {
    final s = v?.toString().trim();
    return s == null || s.isEmpty ? null : s;
  }

  static bool _flag(Object? v) =>
      v == true || v == 1 || v == '1' || v == 'true';

  /// The plugin's `ipv4` is "Not running" or "No IP assigned" when there is
  /// no address, so only something shaped like one counts.
  static String? _address(Object? v) {
    final s = _text(v);
    if (s == null || !_addressShape.hasMatch(s)) return null;
    return s;
  }

  static final RegExp _addressShape = RegExp(r'^[0-9A-Fa-f:.]+$');

  static List<String> _addresses(Object? v) {
    final parts = v is List
        ? [for (final e in v) e.toString()]
        : (v?.toString() ?? '').split('<br>');
    return [
      for (final part in parts)
        if (_address(part) case final address?) address,
    ];
  }
}
