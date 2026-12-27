import 'package:flutter/foundation.dart';

import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/utils/uci_values.dart';

/// A network saved as a Travelmate uplink.
@immutable
class TravelmateNetwork {
  const TravelmateNetwork({
    required this.section,
    required this.radio,
    required this.ssid,
    this.bssid = '',
    this.secured = true,
    this.enabled = true,
  });

  /// The `wireless` section of its station.
  final String section;
  final String radio;
  final String ssid;

  /// The one access point it is tied to, in upper case; empty for any.
  final String bssid;

  final bool secured;

  /// False when Travelmate skips it: switched off, by the user or after too
  /// many failed attempts, or without an uplink at all.
  final bool enabled;

  /// Whether an access point found on [radio] belongs to this network.
  bool covers({
    required String radio,
    required String ssid,
    required String bssid,
  }) =>
      radio == this.radio &&
      ssid == this.ssid &&
      (this.bssid.isEmpty || this.bssid == bssid.trim().toUpperCase());

  /// Whether [other] is the same network. Not by [section]: the router
  /// renames its unnamed sections when their order changes.
  bool isSameAs(TravelmateNetwork other) =>
      other.radio == radio && other.ssid == ssid && other.bssid == bssid;
}

/// What switching to another network takes.
@immutable
class TravelmateSwitch {
  const TravelmateSwitch(this.operations, {this.turnedOff});

  /// Empty when the network is already the one in use.
  final List<UciOperation> operations;

  /// The network switched off along the way, so that Travelmate does not
  /// return to it.
  final String? turnedOff;
}

/// What the router's uplink is doing now.
@immutable
class TravelmateStatus {
  const TravelmateStatus({
    this.section,
    this.radio,
    this.ssid,
    this.signal,
    this.address,
    this.connected = false,
  });

  /// Reads it from `luci-rpc.getWirelessDevices` and
  /// `network.interface dump`: Travelmate's own status file moves between
  /// its versions.
  factory TravelmateStatus.parse({
    required Map<String, dynamic> wirelessDevices,
    required Map<String, dynamic> interfaceDump,
    required String uplinkInterface,
  }) {
    for (final MapEntry(key: radio, :value) in wirelessDevices.entries) {
      final interfaces = value is Map ? value['interfaces'] : null;
      if (interfaces is! List) continue;
      for (final station in interfaces) {
        if (station is! Map) continue;
        final config = station['config'];
        if (config is! Map ||
            uciText(config['mode']) != 'sta' ||
            !uciList(config['network']).contains(uplinkInterface) ||
            uciBool(config['disabled'])) {
          continue;
        }
        final info = station['iwinfo'];
        final signal = info is Map ? info['signal'] : null;
        final uplink = _interface(interfaceDump, uplinkInterface);
        return TravelmateStatus(
          section: uciText(station['section']),
          radio: radio,
          ssid: config['ssid']?.toString(),
          // Zero is how a station without a connection reads.
          signal: signal is int && signal < 0 ? signal : null,
          address: _address(uplink),
          connected: uplink?['up'] == true,
        );
      }
    }
    return const TravelmateStatus();
  }

  final String? section;
  final String? radio;

  /// The network its station is set to, or null while there is none.
  final String? ssid;

  /// In dBm, or null while unknown.
  final int? signal;
  final String? address;

  /// Whether the uplink works: joined, and given an address.
  final bool connected;

  static Map<dynamic, dynamic>? _interface(
    Map<String, dynamic> dump,
    String name,
  ) {
    final interfaces = dump['interface'];
    if (interfaces is! List) return null;
    for (final interface in interfaces) {
      if (interface is Map && interface['interface'] == name) return interface;
    }
    return null;
  }

  static String? _address(Map<dynamic, dynamic>? interface) {
    for (final family in const ['ipv4-address', 'ipv6-address']) {
      final addresses = interface?[family];
      if (addresses is! List || addresses.isEmpty) continue;
      final first = addresses.first;
      if (first is Map) return uciText(first['address']);
    }
    return null;
  }
}
