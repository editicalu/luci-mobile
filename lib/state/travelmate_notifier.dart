import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/services/addon_catalog.dart';
import 'package:luci_mobile/services/api_service.dart';
import 'package:luci_mobile/services/travelmate_planner.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/addon_notifier.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/feature_providers.dart';
import 'package:luci_mobile/state/uci_mutation.dart';
import 'package:luci_mobile/state/wireless_notifier.dart';
import 'package:luci_mobile/utils/uci_values.dart';

final travelmateMutationsProvider = Provider<TravelmateMutations>(
  TravelmateMutations.new,
);

/// Saves networks as Travelmate uplinks.
class TravelmateMutations {
  TravelmateMutations(this.ref);

  final Ref ref;

  /// What joining this network takes on a router where Travelmate manages
  /// [radio], or null where it does not and the app connects by itself.
  ///
  /// Throws when that cannot be told. Guessing "no Travelmate" would be the
  /// harmful answer: connecting directly reuses the radio's station section,
  /// which on such a router is one of the user's saved networks.
  Future<List<UciOperation>?> planJoin({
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

    final caps = await ref.read(capabilitiesProvider.future);
    final probed = caps.isProbed && !caps.probeFailed;
    if (probed && !caps.uciConfigs.contains(TravelmatePlanner.config)) {
      return null;
    }

    final Map<String, dynamic> travelmate;
    try {
      travelmate = await uciConfigValues(
        api,
        session,
        TravelmatePlanner.config,
      );
    } on RpcException catch (e) {
      if (e.isNotFound) return null;
      rethrow;
    }
    final uplinkInterface = TravelmatePlanner.uplinkInterface(
      travelmate,
      radio,
    );
    if (uplinkInterface == null) return null;

    return TravelmatePlanner.planJoin(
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

  /// Applies [ops] with the router's rollback protection. Travelmate restarts
  /// by itself when its config changes, and then picks an uplink.
  Future<ApplyOutcome?> apply(
    List<UciOperation> ops, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    final outcome = await applyUciOperations(
      ref,
      ops,
      describe: 'Travelmate uplink',
      onPhase: onPhase,
    );
    if (ref.mounted) {
      ref.invalidate(wirelessConfigProvider);
      ref.invalidate(addonProvider(AddonCatalog.travelmate));
    }
    return outcome;
  }
}
