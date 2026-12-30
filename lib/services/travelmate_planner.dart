import 'package:luci_mobile/models/travelmate_network.dart';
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
/// It tries networks one radio at a time, and those of one radio in the
/// order of their `wireless` sections. While one works it looks no further,
/// so switching to another takes both being first and stopping the one in
/// use. Enabling a station directly is not an alternative: Travelmate can
/// find it before it has an address, and choose again.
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

  /// The radios Travelmate manages, in the order it tries them. Empty while
  /// it is off or not set up.
  static List<String> managedRadios({
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
  }) {
    final radios = [
      for (final radio in uciSections(wireless, 'wifi-device'))
        if (uplinkInterface(travelmate, radio.key) != null) radio.key,
    ];
    final global = travelmate['global'];
    final reversed = global is Map && uciBool(global['trm_revradio']);
    return reversed ? radios.reversed.toList() : radios;
  }

  /// The networks saved as uplinks, in the order Travelmate tries them.
  static List<TravelmateNetwork> networks({
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
  }) {
    final radios = managedRadios(wireless: wireless, travelmate: travelmate);
    if (radios.isEmpty) return const [];
    // One interface serves every radio.
    final interface = uplinkInterface(travelmate, radios.first)!;
    final stations = _uplinkStations(wireless, interface);
    return [
      for (final radio in radios)
        for (final station in stations)
          if (uciText(station.value['device']) == radio)
            _network(station, radio, travelmate),
    ];
  }

  static TravelmateNetwork _network(
    MapEntry<String, Map<String, dynamic>> station,
    String radio,
    Map<String, dynamic> travelmate,
  ) {
    final values = station.value;
    final security = uciText(values['encryption']) ?? 'none';
    final uplink = _uplinkOf(travelmate, values);
    return TravelmateNetwork(
      section: station.key,
      radio: radio,
      ssid: values['ssid']?.toString() ?? '',
      bssid: _normalBssid(uciText(values['bssid'])),
      secured: security != 'none' && security != 'owe',
      hasPassword: security.startsWith('psk') || security.startsWith('sae'),
      enabled: uplink != null && uciBool(uplink.value['enabled']),
    );
  }

  /// What makes Travelmate connect to a network now: [planJoin], and the
  /// network in use making way for it. The parameters are [planJoin]'s.
  static TravelmateSwitch planConnect({
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
    required String uplinkInterface,
    required String radio,
    required String ssid,
    required String encryption,
    String key = '',
    String bssid = '',
    bool hidden = false,
  }) => _switchTo(
    _station(wireless, radio, ssid, bssid)?.key ?? _freeSection(wireless),
    radio: radio,
    wireless: wireless,
    travelmate: travelmate,
    uplinkInterface: uplinkInterface,
    join: planJoin(
      wireless: wireless,
      travelmate: travelmate,
      uplinkInterface: uplinkInterface,
      radio: radio,
      ssid: ssid,
      encryption: encryption,
      key: key,
      bssid: bssid,
      hidden: hidden,
    ),
  );

  /// What makes Travelmate connect to a [saved] network now, with a new
  /// [password] or else the one the router has. Null when it is no longer
  /// there, or Travelmate no longer manages its radio.
  static TravelmateSwitch? planConnectSaved(
    TravelmateNetwork saved, {
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
    String? password,
  }) {
    final current = _find(saved, wireless: wireless, travelmate: travelmate);
    if (current == null) return null;
    final station = wireless[current.section] as Map;
    return _switchTo(
      current.section,
      radio: current.radio,
      wireless: wireless,
      travelmate: travelmate,
      uplinkInterface: uplinkInterface(travelmate, current.radio)!,
      join: [
        if (password != null && station['key']?.toString() != password)
          UciSet(
            'wireless',
            section: current.section,
            values: {'key': password},
          ),
        ..._enableUplink(
          travelmate,
          current.radio,
          current.ssid,
          current.bssid,
        ),
      ],
    );
  }

  /// What switches the networks in [off] on again, which [planConnect] had
  /// switched off for an attempt that has ended. [connectedOn] is the radio
  /// of the network it was for, when that is the one in use now.
  ///
  /// Travelmate starts over when its config changes, and then stays with a
  /// network that works. Only with "prefer better networks" on does it leave
  /// that for one on a radio it tries earlier, which would undo the user's
  /// choice; those stay off.
  static ({List<UciOperation> operations, List<TravelmateNetwork> stayOff})
  planSwitchOn(
    Iterable<TravelmateNetwork> off, {
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
    String? connectedOn,
  }) {
    final global = travelmate['global'];
    final prefersBetter = global is Map && uciBool(global['trm_proactive']);
    final better = connectedOn != null && prefersBetter
        ? _radiosBefore(connectedOn, wireless: wireless, travelmate: travelmate)
        : const <String>{};
    final operations = <UciOperation>[];
    final stayOff = <TravelmateNetwork>[];
    for (final network in off) {
      final uplink = _uplink(
        travelmate,
        network.radio,
        network.ssid,
        network.bssid,
      );
      // Forgotten since, or already on.
      if (uplink == null || uciBool(uplink.value['enabled'])) continue;
      if (better.contains(network.radio)) {
        stayOff.add(network);
        continue;
      }
      operations.add(
        UciSet(config, section: uplink.key, values: const {'enabled': '1'}),
      );
    }
    return (operations: operations, stayOff: stayOff);
  }

  /// Removes a [saved] network: its station, and the uplink that goes with
  /// it. Empty when it is no longer there.
  static List<UciOperation> planForget(
    TravelmateNetwork saved, {
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
  }) {
    final current = _find(saved, wireless: wireless, travelmate: travelmate);
    if (current == null) return const [];
    final station = Map<String, dynamic>.from(wireless[current.section] as Map);
    // Another station may use the same uplink; LuCI keeps it then, too.
    final shared = uciSections(wireless, 'wifi-iface').any(
      (s) =>
          s.key != current.section &&
          uciText(s.value['device']) == current.radio &&
          s.value['ssid']?.toString() == current.ssid &&
          _normalBssid(uciText(s.value['bssid'])) == current.bssid,
    );
    final uplink = shared ? null : _uplinkOf(travelmate, station);
    // Travelmate stops adding open networks at a limit, counted here.
    final global = travelmate['global'];
    final counter = global is Map ? uciText(global['trm_autoaddcnt']) : null;
    final added = uplink != null && uciBool(uplink.value['opensta'])
        ? int.tryParse(counter ?? '') ?? 0
        : 0;
    return [
      UciRemove('wireless', section: current.section),
      if (added > 0)
        UciSet(
          config,
          section: 'global',
          values: {'trm_autoaddcnt': '${added - 1}'},
        ),
      if (uplink != null) UciRemove(config, section: uplink.key),
    ];
  }

  /// Puts the saved networks in the order of [sections], their stations'
  /// section names. Empty when they are already in it.
  ///
  /// Only the order within a radio changes: stations trade places with
  /// others of the same radio and every other section stays where it is.
  /// Across radios the order means nothing to Travelmate.
  static List<UciOperation> planOrder(
    List<String> sections, {
    required Map<String, dynamic> wireless,
  }) {
    String? radioOf(String section) {
      final values = wireless[section];
      return values is Map ? uciText(values['device']) : null;
    }

    final waiting = <String?, List<String>>{};
    for (final section in sections) {
      // One forgotten since the list was read has no place to take.
      if (!wireless.containsKey(section)) continue;
      waiting.putIfAbsent(radioOf(section), () => []).add(section);
    }
    final moving = {for (final group in waiting.values) ...group};
    final before = wireless.keys.toList();
    final after = [
      for (final section in before)
        if (moving.contains(section))
          waiting[radioOf(section)]!.removeAt(0)
        else
          section,
    ];
    return [
      if (!_sameOrder(before, after)) UciOrder('wireless', sections: after),
    ];
  }

  /// [join], then [section] moved ahead of the other networks on [radio] and
  /// the station in use stopped, so that Travelmate has to choose again and
  /// finds [section] first.
  static TravelmateSwitch _switchTo(
    String section, {
    required String radio,
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
    required String uplinkInterface,
    required List<UciOperation> join,
  }) {
    final others = [
      for (final station in _uplinkStations(wireless, uplinkInterface))
        if (station.key != section) station,
    ];
    final inUse = [
      for (final station in others)
        if (!uciBool(station.value['disabled'])) station,
    ];
    final chosen = wireless[section];
    if (inUse.isEmpty && chosen is Map && !uciBool(chosen['disabled'])) {
      return TravelmateSwitch(join);
    }

    final rivals = {
      for (final station in others)
        if (uciText(station.value['device']) == radio) station.key,
    };
    final before = wireless.keys.toList();
    final after = [
      for (final name in before)
        if (name != section) name,
    ];
    final first = after.indexWhere(rivals.contains);
    if (first >= 0) after.insert(first, section);
    final position = before.indexOf(section);
    final behind =
        position < 0 || position > before.indexWhere(rivals.contains);

    // A radio Travelmate tries earlier wins whatever the order, in use or
    // not, so every network it could choose there has to be off meanwhile.
    final earlier = _radiosBefore(
      radio,
      wireless: wireless,
      travelmate: travelmate,
    );
    final inTheWay = <String, TravelmateNetwork>{};
    for (final station in others) {
      final its = uciText(station.value['device']);
      if (its == null || !earlier.contains(its)) continue;
      final uplink = _uplinkOf(travelmate, station.value);
      if (uplink == null || !uciBool(uplink.value['enabled'])) continue;
      inTheWay[uplink.key] = _network(station, its, travelmate);
    }
    return TravelmateSwitch([
      ...join,
      if (first >= 0 && behind) UciOrder('wireless', sections: after),
      for (final station in inUse)
        UciSet(
          'wireless',
          section: station.key,
          values: const {'disabled': '1'},
        ),
      for (final uplink in inTheWay.keys)
        UciSet(config, section: uplink, values: const {'enabled': '0'}),
    ], turnedOff: inTheWay.values.toList());
  }

  /// The radios Travelmate tries before [radio].
  static Set<String> _radiosBefore(
    String radio, {
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
  }) => managedRadios(
    wireless: wireless,
    travelmate: travelmate,
  ).takeWhile((other) => other != radio).toSet();

  /// The operations that make [ssid] an enabled uplink on [radio].
  ///
  /// Empty when it already is one with these credentials. Travelmate then
  /// connects to it when it finds nothing better; [planConnect] is what makes
  /// it do so now.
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

  /// The stations attached to Travelmate's interface, in `wireless` order.
  static List<MapEntry<String, Map<String, dynamic>>> _uplinkStations(
    Map<String, dynamic> wireless,
    String uplinkInterface,
  ) => [
    for (final station in uciSections(wireless, 'wifi-iface'))
      if (uciText(station.value['mode']) == 'sta' &&
          uciList(station.value['network']).contains(uplinkInterface))
        station,
  ];

  /// The uplink that goes with a [station]: the same radio, SSID and BSSID.
  static MapEntry<String, Map<String, dynamic>>? _uplinkOf(
    Map<String, dynamic> travelmate,
    Map<String, dynamic> station,
  ) => _uplink(
    travelmate,
    uciText(station['device']) ?? '',
    station['ssid']?.toString() ?? '',
    uciText(station['bssid']) ?? '',
  );

  static MapEntry<String, Map<String, dynamic>>? _uplink(
    Map<String, dynamic> travelmate,
    String radio,
    String ssid,
    String bssid,
  ) {
    for (final entry in uciSections(travelmate, 'uplink')) {
      final s = entry.value;
      if (uciText(s['device']) == radio &&
          s['ssid']?.toString() == ssid &&
          _normalBssid(uciText(s['bssid'])) == _normalBssid(bssid)) {
        return entry;
      }
    }
    return null;
  }

  /// [saved] as the router has it now.
  static TravelmateNetwork? _find(
    TravelmateNetwork saved, {
    required Map<String, dynamic> wireless,
    required Map<String, dynamic> travelmate,
  }) {
    final all = networks(wireless: wireless, travelmate: travelmate);
    return all.where(saved.isSameAs).firstOrNull;
  }

  static bool _sameOrder(List<String> a, List<String> b) {
    for (final (i, section) in a.indexed) {
      if (b[i] != section) return false;
    }
    return true;
  }

  /// Whether Travelmate has switched this network off, as it does after too
  /// many failed attempts.
  static bool isSwitchedOff(
    Map<String, dynamic> travelmate, {
    required String radio,
    required String ssid,
  }) {
    final uplinks = [
      for (final entry in uciSections(travelmate, 'uplink'))
        if (uciText(entry.value['device']) == radio &&
            entry.value['ssid']?.toString() == ssid)
          entry.value,
    ];
    return uplinks.isNotEmpty &&
        !uplinks.any((uplink) => uciBool(uplink['enabled']));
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
    final uplink = _uplink(travelmate, radio, ssid, bssid);
    if (uplink != null) {
      // Travelmate switches an uplink off after too many failed attempts, so
      // joining it again has to switch it back on.
      return [
        if (!uciBool(uplink.value['enabled']))
          UciSet(config, section: uplink.key, values: {'enabled': '1'}),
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
