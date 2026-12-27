import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/models/travelmate_network.dart';
import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/models/wifi_scan_result.dart';
import 'package:luci_mobile/services/addon_catalog.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/interfaces/api_service_interface.dart';
import 'package:luci_mobile/services/travelmate_planner.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/addon_notifier.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/router_session.dart';
import 'package:luci_mobile/state/uci_mutation.dart';
import 'package:luci_mobile/state/wireless_notifier.dart';
import 'package:luci_mobile/utils/logger.dart';
import 'package:luci_mobile/utils/uci_values.dart';

/// How Travelmate is set up, and the networks saved in it.
@immutable
class TravelmateSetup {
  const TravelmateSetup({
    this.enabled = false,
    this.uplinkInterface,
    this.radios = const [],
    this.networks = const [],
  });

  final bool enabled;

  /// The interface uplinks attach to, or null until Travelmate's interface
  /// wizard has made one.
  final String? uplinkInterface;

  /// The radios Travelmate manages, in the order it tries them.
  final List<String> radios;

  /// The saved networks, in the order Travelmate tries them.
  final List<TravelmateNetwork> networks;
}

/// A network found by a scan, and the radio that found it.
typedef TravelmateNearby = ({String radio, WifiScanResult network});

/// A network Travelmate was asked to connect to.
typedef TravelmateTarget = ({String radio, String ssid});

/// Travelmate's configuration, read again whenever its add-on page is.
final travelmateSetupProvider = FutureProvider.autoDispose<TravelmateSetup>((
  ref,
) async {
  final session = ref.watch(sessionProvider);
  final api = ref.watch(apiServiceProvider);
  await ref.watch(addonProvider(AddonCatalog.travelmate).future);
  if (session == null || api == null) return const TravelmateSetup();

  final travelmate = await uciConfigValues(
    api,
    session,
    TravelmatePlanner.config,
  );
  final wireless = await uciConfigValues(api, session, 'wireless');
  final global = travelmate['global'];
  return TravelmateSetup(
    enabled: global is Map && uciBool(global['trm_enabled']),
    uplinkInterface: global is Map ? uciText(global['trm_iface']) : null,
    radios: TravelmatePlanner.managedRadios(
      wireless: wireless,
      travelmate: travelmate,
    ),
    networks: TravelmatePlanner.networks(
      wireless: wireless,
      travelmate: travelmate,
    ),
  );
}, retry: (_, _) => null);

/// What the uplink is doing, kept up to date while the page is open:
/// Travelmate can move to another network by itself.
final travelmateStatusProvider = FutureProvider.autoDispose<TravelmateStatus>((
  ref,
) async {
  final session = ref.watch(sessionProvider);
  final api = ref.watch(apiServiceProvider);
  final interface = await ref.watch(
    travelmateSetupProvider.selectAsync((setup) => setup.uplinkInterface),
  );
  if (session == null || api == null || interface == null) {
    return const TravelmateStatus();
  }
  try {
    return await _readStatus(api, session, interface);
  } finally {
    // Also after a failure: the router does not answer while its radios
    // restart, which is when this is watched.
    if (ref.mounted) {
      final next = Timer(const Duration(seconds: 10), ref.invalidateSelf);
      ref.onDispose(next.cancel);
    }
  }
}, retry: (_, _) => null);

/// The networks in range of the radios Travelmate manages, strongest first:
/// each once per radio, however many access points it has.
final travelmateNearbyProvider =
    FutureProvider.autoDispose<List<TravelmateNearby>>(
      _scanNearby,
      retry: (_, _) => null,
    );

Future<List<TravelmateNearby>> _scanNearby(Ref ref) async {
  ref.watch(sessionProvider.select((session) => session?.routerId));
  final appState = ref.read(appStateProvider);
  var stopped = false;
  var scanning = false;
  ref.onDispose(() {
    stopped = true;
    if (scanning) appState.cancelWirelessScan();
  });

  // As text, which is equal when it reads the same: a list is not, and every
  // change to a saved network would start another scan.
  final managed = await ref.watch(
    travelmateSetupProvider.selectAsync((setup) => setup.radios.join(' ')),
  );
  final radios = uciList(managed);
  final found = <String, TravelmateNearby>{};
  (Object, StackTrace)? failure;
  // One at a time: the app cancels a running scan to start another.
  for (final device in appState.getAvailableRadioDevices()) {
    if (stopped) break;
    final radio = device['radioName'];
    final ifname = device['ifname'];
    if (radio == null || ifname == null || !radios.contains(radio)) continue;
    scanning = true;
    try {
      final results = await appState.scanWirelessNetworks(device: ifname);
      for (final network in results) {
        // Hidden networks have no name to tell them apart by.
        final hidden = network.ssid.isEmpty;
        final key = '$radio $hidden ${hidden ? network.bssid : network.ssid}';
        final known = found[key]?.network;
        if (known != null && known.signal >= network.signal) continue;
        found[key] = (radio: radio, network: network);
      }
    } catch (e, stack) {
      Logger.exception('Scanning on $radio failed', e, stack);
      failure ??= (e, stack);
    } finally {
      scanning = false;
    }
  }
  // One radio that cannot scan does not hide what the other one found.
  if (found.isEmpty && failure != null) {
    Error.throwWithStackTrace(failure.$1, failure.$2);
  }
  return found.values.toList()
    ..sort((a, b) => b.network.signal.compareTo(a.network.signal));
}

Future<TravelmateStatus> _readStatus(
  IApiService api,
  RouterSession session,
  String uplinkInterface,
) async {
  Future<Map<String, dynamic>> read(String object, String method) async {
    final answer = await api.call(
      session.ipAddress,
      session.sysauth,
      session.useHttps,
      object: object,
      method: method,
      params: const {},
    );
    if (answer is List && answer.length > 1 && answer[1] is Map) {
      return Map<String, dynamic>.from(answer[1] as Map);
    }
    final status = answer is List && answer.isNotEmpty ? answer.first : null;
    throw RpcException(
      object: object,
      method: method,
      status: status is int ? status : null,
    );
  }

  return TravelmateStatus.parse(
    wirelessDevices: await read('luci-rpc', 'getWirelessDevices'),
    interfaceDump: await read('network.interface', 'dump'),
    uplinkInterface: uplinkInterface,
  );
}

/// How an attempt to connect ended.
enum TravelmateResult {
  connected,

  /// Travelmate gave up on the network and switched it off, which it does
  /// after too many failed attempts.
  refused,

  /// Travelmate connected to another network instead.
  other,

  /// Neither, so far. Travelmate keeps trying.
  pending,
}

/// [TravelmateResult], with the network connected to when it is another, and
/// the networks that were switched off for the attempt and still are.
typedef TravelmateOutcome = ({
  TravelmateResult result,
  String? ssid,
  List<String> stillOff,
});

final travelmateMutationsProvider = Provider<TravelmateMutations>(
  TravelmateMutations.new,
);

/// Saves networks as Travelmate uplinks, and switches between them.
class TravelmateMutations {
  TravelmateMutations(this.ref);

  final Ref ref;

  /// The networks switched off for an attempt that has not ended, by router.
  final Map<String, List<TravelmateNetwork>> _off = {};

  /// Counts the attempts to connect: a newer one ends those before it.
  int _attempt = 0;

  /// What connecting to this network takes on a router where Travelmate
  /// manages [radio], or null where it does not and the app connects by
  /// itself.
  ///
  /// Throws when that cannot be told. Guessing "no Travelmate" would be the
  /// harmful answer: connecting directly reuses the radio's station section,
  /// which on such a router is one of the user's saved networks.
  Future<TravelmateSwitch?> planConnect({
    required String radio,
    required String ssid,
    required String encryption,
    String key = '',
    String bssid = '',
    bool hidden = false,
  }) async {
    final session = ref.read(sessionProvider);
    final api = ref.read(apiServiceProvider);
    if (session == null || api == null) return null;

    // Only a hint: a config whose probe timed out is not among them either.
    final caps = await ref.read(capabilitiesProvider.future);
    final installed = caps.uciConfigs.contains(TravelmatePlanner.config);

    final Map<String, dynamic> travelmate;
    try {
      travelmate = await uciConfigValues(
        api,
        session,
        TravelmatePlanner.config,
      );
    } on RpcException catch (e) {
      if (e.isNotFound) return null;
      // How a router without Travelmate answers: nothing there grants access
      // to its config. By status, as a session that ended is denied too.
      if (e.status == 6 && !installed) return null;
      rethrow;
    }
    final uplinkInterface = TravelmatePlanner.uplinkInterface(
      travelmate,
      radio,
    );
    if (uplinkInterface == null) return null;

    return TravelmatePlanner.planConnect(
      wireless: await uciConfigValues(api, session, 'wireless'),
      travelmate: travelmate,
      uplinkInterface: uplinkInterface,
      radio: radio,
      ssid: ssid,
      encryption: encryption,
      key: key,
      bssid: bssid,
      hidden: hidden,
    );
  }

  /// What connecting to a [saved] network takes, with a new [password] if
  /// there is one, or null when the router no longer has it.
  Future<TravelmateSwitch?> planConnectSaved(
    TravelmateNetwork saved, {
    String? password,
  }) => _withConfigs(
    (wireless, travelmate) => TravelmatePlanner.planConnectSaved(
      saved,
      wireless: wireless,
      travelmate: travelmate,
      password: password,
    ),
  );

  /// What forgetting a [saved] network takes; nothing when the router no
  /// longer has it.
  Future<List<UciOperation>> planForget(TravelmateNetwork saved) async =>
      await _withConfigs(
        (wireless, travelmate) => TravelmatePlanner.planForget(
          saved,
          wireless: wireless,
          travelmate: travelmate,
        ),
      ) ??
      const [];

  /// What putting the saved networks in the order of [sections] takes.
  Future<List<UciOperation>> planOrder(List<String> sections) async =>
      await _withConfigs(
        (wireless, _) =>
            TravelmatePlanner.planOrder(sections, wireless: wireless),
      ) ??
      const [];

  /// Plans against the configs as they are now, not as the page last read
  /// them: Travelmate rewrites both by itself.
  Future<T?> _withConfigs<T>(
    T? Function(Map<String, dynamic> wireless, Map<String, dynamic> travelmate)
    plan,
  ) async {
    final session = ref.read(sessionProvider);
    final api = ref.read(apiServiceProvider);
    if (session == null || api == null) return null;
    return plan(
      await uciConfigValues(api, session, 'wireless'),
      await uciConfigValues(api, session, TravelmatePlanner.config),
    );
  }

  /// Applies [ops] with the router's rollback protection. Travelmate restarts
  /// by itself when its config changes, and then picks an uplink.
  Future<ApplyOutcome?> apply(
    List<UciOperation> ops, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    final outcome = await _write(ops, onPhase: onPhase);
    if (ref.mounted) refresh();
    return outcome;
  }

  /// Applies [plan], so that Travelmate connects to [target]. [follow] is
  /// what comes next: it says how that ends, and switches the networks that
  /// had to go off for it on again.
  Future<ApplyOutcome?> connect(
    TravelmateTarget target,
    TravelmateSwitch plan, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    final router = ref.read(sessionProvider)?.routerId;
    if (router == null) return null;
    final attempt = ++_attempt;
    // Whatever becomes of it: a change that was not confirmed can be in
    // effect all the same. An attempt this one cuts short leaves its own.
    _off[router] = [...?_off[router], ...plan.turnedOff];

    var applied = false;
    try {
      final outcome = await _write(plan.operations, onPhase: onPhase);
      applied = outcome?.succeeded ?? false;
      return outcome;
    } finally {
      if (applied) {
        _off[router]?.removeWhere(
          (network) =>
              network.radio == target.radio && network.ssid == target.ssid,
        );
      } else {
        // Nobody follows this one.
        unawaited(_switchBackOn(router, over: () => _isOver(attempt, router)));
      }
    }
  }

  /// Applies [ops]. Without any there is nothing to write, which is only good
  /// news when no failed change was left behind: the router includes those in
  /// what it reads back, so they look as if they were in effect.
  Future<ApplyOutcome?> _write(
    List<UciOperation> ops, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    if (ops.isNotEmpty) {
      return applyUciOperations(
        ref,
        ops,
        describe: 'Travelmate uplink',
        onPhase: onPhase,
      );
    }
    final session = ref.read(sessionProvider);
    final service = ref.read(uciChangesetServiceProvider);
    if (session == null || service == null) return null;
    final staged = await service.pending(session);
    final left = staged.configs.intersection(const {
      'wireless',
      TravelmatePlanner.config,
    });
    return ApplyOutcome(
      phase: left.isEmpty ? ApplyPhase.confirmed : ApplyPhase.failed,
      applied: const UciChangeSet.empty(),
      stillStaged: left,
    );
  }

  /// Whether [attempt] is no longer the one to finish, on [router]. Being
  /// logged out does not end it: the app logs in again by itself.
  bool _isOver(int attempt, String router) {
    if (!ref.mounted || attempt != _attempt) return true;
    final session = ref.read(sessionProvider);
    return session != null && session.routerId != router;
  }

  /// Switches the networks in [_off] on again, and returns those that stay
  /// off. Several tries: the router's radios may be restarting, and the phone
  /// may well be on one of them.
  Future<List<TravelmateNetwork>> _switchBackOn(
    String router, {
    required bool Function() over,
    String? connectedOn,
    Duration interval = const Duration(seconds: 5),
    int tries = 6,
  }) async {
    for (var i = 0; i < tries; i++) {
      final off = _off[router] ?? const <TravelmateNetwork>[];
      if (off.isEmpty) return const [];
      if (i > 0) await Future<void>.delayed(interval);
      // The next attempt has taken them over.
      if (over()) return const [];
      try {
        final plan = await _withConfigs(
          (wireless, travelmate) => TravelmatePlanner.planSwitchOn(
            off,
            wireless: wireless,
            travelmate: travelmate,
            connectedOn: connectedOn,
          ),
        );
        if (plan == null || over()) continue;
        final outcome = await _write(plan.operations);
        if (over()) return const [];
        if (outcome?.succeeded ?? false) {
          _off.remove(router);
          return plan.stayOff;
        }
      } catch (e, stack) {
        Logger.exception('Could not switch networks on again', e, stack);
      }
    }
    return over() ? const [] : _off.remove(router) ?? const [];
  }

  /// Reads the saved networks and the switches again.
  void refresh() {
    ref.invalidate(wirelessConfigProvider);
    ref.invalidate(addonProvider(AddonCatalog.travelmate));
  }

  /// Sees an attempt to connect to [target] through, for about two minutes:
  /// Travelmate can take one to start looking, and a wrong password only
  /// shows once its attempts have run out. Then switches the networks that
  /// went off for it on again, also when the page that asked is gone.
  ///
  /// Null when a newer attempt took its place, or Travelmate was switched off
  /// meanwhile.
  Future<TravelmateOutcome?> follow(
    TravelmateTarget target, {
    Duration interval = const Duration(seconds: 5),
    int polls = 24,
  }) async {
    final router = ref.read(sessionProvider)?.routerId;
    if (router == null) return null;
    final attempt = ++_attempt;
    bool over() => _isOver(attempt, router);

    final seen = await _watch(
      target,
      over: over,
      // Switching networks on restarts Travelmate, which is not done yet
      // when the uplink comes up: it goes on to the login page and the VPN.
      sightings: (_off[router] ?? const []).isEmpty ? 1 : 2,
      interval: interval,
      polls: polls,
    );
    if (over()) return null;
    final stillOff = await _switchBackOn(
      router,
      over: over,
      connectedOn: seen?.result == TravelmateResult.connected
          ? target.radio
          : null,
      interval: interval,
    );
    if (over()) return null;

    refresh();
    ref.invalidate(travelmateStatusProvider);
    unawaited(_refreshDashboard());
    if (seen == null) return null;
    return (
      result: seen.result,
      ssid: seen.ssid,
      stillOff: [for (final network in stillOff) network.ssid],
    );
  }

  /// The scanner takes its interfaces from the dashboard's data, and the
  /// Interfaces page shows it: the station's moved with the switch.
  Future<void> _refreshDashboard() async {
    try {
      await ref.read(appStateProvider).fetchDashboardData();
    } catch (e, stack) {
      Logger.exception('Refresh after a Travelmate switch failed', e, stack);
    }
  }

  /// Watches Travelmate until it is connected to [target], [sightings] times
  /// in a row, or it is clear that it will not be.
  Future<({TravelmateResult result, String? ssid})?> _watch(
    TravelmateTarget target, {
    required bool Function() over,
    required int sightings,
    required Duration interval,
    required int polls,
  }) async {
    String? elsewhere;
    var seenElsewhere = 0;
    var seenConnected = 0;
    var shown = false;
    for (var i = 0; i < polls; i++) {
      await Future<void>.delayed(interval);
      if (over()) return null;
      final session = ref.read(sessionProvider);
      final api = ref.read(apiServiceProvider);
      if (session == null || api == null) continue;

      try {
        final travelmate = await uciConfigValues(
          api,
          session,
          TravelmatePlanner.config,
        );
        final interface = TravelmatePlanner.uplinkInterface(
          travelmate,
          target.radio,
        );
        // Switched off meanwhile; there is nothing left to wait for.
        if (interface == null) return null;

        final status = await _readStatus(api, session, interface);
        if (over()) return null;
        // The page can show what the switch changed, now that the router
        // answers.
        if (!shown) refresh();
        shown = true;
        final connected = status.connected ? status.ssid : null;
        if (connected == target.ssid && status.radio == target.radio) {
          if (++seenConnected < sightings) continue;
          return (result: TravelmateResult.connected, ssid: target.ssid);
        }
        seenConnected = 0;
        if (TravelmatePlanner.isSwitchedOff(
          travelmate,
          radio: target.radio,
          ssid: target.ssid,
        )) {
          return (result: TravelmateResult.refused, ssid: connected);
        }
        // The old network can still be up for a moment after the switch, so
        // one sighting does not mean Travelmate chose it.
        seenElsewhere = connected != null && connected == elsewhere
            ? seenElsewhere + 1
            : 1;
        elsewhere = connected;
        if (connected != null && seenElsewhere >= 3) {
          return (result: TravelmateResult.other, ssid: connected);
        }
      } catch (e, stack) {
        // The router's radios restart while it switches, and the phone may
        // well be on one of them.
        Logger.exception('Could not follow the Travelmate switch', e, stack);
      }
    }
    return (result: TravelmateResult.pending, ssid: null);
  }
}
