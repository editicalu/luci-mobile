import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/utils/uci_values.dart';

/// Joins networks the way Travelmate expects them to be joined.
///
/// Travelmate owns every station on the radios it manages: it picks one,
/// enables it and disables the rest. A station counts for it only when the
/// `travelmate` config has an enabled `uplink` section with the same radio,
/// SSID and BSSID, so one written to `wireless` alone is switched off again
/// on its next run.
///
/// Pure functions of already-fetched configs, so the rules are testable
/// without a router.
class TravelmatePlanner {
  const TravelmatePlanner._();

  static const String config = 'travelmate';

  /// The network interface Travelmate attaches uplinks on [radio] to, or null
  /// when it does not manage that radio: it is switched off, was never set
  /// up, or is restricted to other radios.
  static String? uplinkInterface(
    Map<String, dynamic> travelmate,
    String radio,
  ) {
    final global = travelmate['global'];
    if (global is! Map || !uciBool(global['trm_enabled'])) return null;
    final radios = uciList(global['trm_radio']);
    if (radios.isNotEmpty && !radios.contains(radio)) return null;
    return uciText(global['trm_iface']);
  }

  /// The operations that make [ssid] an enabled uplink on [radio].
  ///
  /// Empty when it already is one with these credentials. Other stations are
  /// left alone: they are the networks the user saved elsewhere.
  ///
  /// [bssid] is only written for a [hidden] network, as Travelmate's own page
  /// does. Pinning a visible one would tie a hotel's whole network to the
  /// access point that happened to be nearest.
  static List<UciOperation> planJoin({
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
    required String uplinkInterface,
    required String radio,
    required String ssid,
    required String encryption,
    String key = '',
    String bssid = '',
    bool hidden = false,
  }) {
    final station = _station(wireless, radio, ssid, bssid);
    if (station != null) {
      return [
        ..._updateStation(station, uplinkInterface, encryption, key),
        ..._enableUplink(
          travelmate,
          radio,
          ssid,
          uciText(station.value['bssid']) ?? '',
        ),
      ];
    }

    final pinned = hidden ? _normalBssid(bssid) : '';
    return [
      UciAdd(
        'wireless',
        type: 'wifi-iface',
        name: _freeSection(wireless),
        values: {
          'device': radio,
          'mode': 'sta',
          'network': uplinkInterface,
          'ssid': ssid,
          if (pinned.isNotEmpty) 'bssid': pinned,
          'encryption': encryption,
          if (key.isNotEmpty) 'key': key,
          // Travelmate enables the station it chooses. Coming up on its own
          // would put two stations on the radio at once.
          'disabled': '1',
        },
      ),
      ..._enableUplink(travelmate, radio, ssid, pinned),
    ];
  }

  /// The station already configured for this network, whoever wrote it.
  static MapEntry<String, Map<String, dynamic>>? _station(
    Map<String, dynamic> wireless,
    String radio,
    String ssid,
    String bssid,
  ) {
    for (final entry in uciSections(wireless, 'wifi-iface')) {
      final s = entry.value;
      if (uciText(s['mode']) != 'sta' || uciText(s['device']) != radio) {
        continue;
      }
      if (s['ssid']?.toString() != ssid) continue;
      // A station without a BSSID covers every access point of the network.
      final pinned = _normalBssid(uciText(s['bssid']));
      if (pinned.isEmpty || pinned == _normalBssid(bssid)) return entry;
    }
    return null;
  }

  static List<UciOperation> _updateStation(
    MapEntry<String, Map<String, dynamic>> station,
    String uplinkInterface,
    String encryption,
    String key,
  ) {
    final current = station.value;
    final security = uciText(current['encryption']) ?? '';
    // `psk2+ccmp` is `psk2` with the cipher spelled out; keep the detail.
    final sameSecurity =
        security == encryption || security.startsWith('$encryption+');
    final values = <String, String>{
      if (!uciList(current['network']).contains(uplinkInterface))
        'network': uplinkInterface,
      if (!sameSecurity) 'encryption': encryption,
      if (key.isNotEmpty && current['key']?.toString() != key) 'key': key,
    };
    return [
      if (values.isNotEmpty)
        UciSet('wireless', section: station.key, values: values),
      // An open network must not keep the password it used to have.
      if (key.isEmpty && current['key'] != null)
        UciRemove('wireless', section: station.key, option: 'key'),
    ];
  }

  static List<UciOperation> _enableUplink(
    Map<String, dynamic> travelmate,
    String radio,
    String ssid,
    String bssid,
  ) {
    for (final entry in uciSections(travelmate, 'uplink')) {
      final s = entry.value;
      if (uciText(s['device']) != radio || s['ssid']?.toString() != ssid) {
        continue;
      }
      if (_normalBssid(uciText(s['bssid'])) != _normalBssid(bssid)) continue;
      // Travelmate switches an uplink off after too many failed attempts, so
      // joining it again has to switch it back on.
      return [
        if (!uciBool(s['enabled']))
          UciSet(config, section: entry.key, values: {'enabled': '1'}),
      ];
    }

    final global = travelmate['global'];
    final vpn = global is Map ? uciText(global['trm_stdvpniface']) : null;
    return [
      UciAdd(
        config,
        type: 'uplink',
        values: {
          'enabled': '1',
          'device': radio,
          'ssid': ssid,
          if (bssid.isNotEmpty) 'bssid': bssid,
          // The VPN the user chose for every new uplink.
          if (vpn != null) ...{'vpn': '1', 'vpniface': vpn},
        },
        identity: const ['ssid', 'device', 'bssid'],
      ),
    ];
  }

  /// A `trm_uplinkN` name that is not taken. The prefix is what Travelmate's
  /// setup looks for when it moves its stations to another interface.
  static String _freeSection(Map<String, dynamic> wireless) {
    var n = uciSections(wireless, 'wifi-iface').length + 1;
    while (wireless.containsKey('trm_uplink$n')) {
      n++;
    }
    return 'trm_uplink$n';
  }

  static String _normalBssid(String? bssid) =>
      (bssid ?? '').trim().toUpperCase();
}
