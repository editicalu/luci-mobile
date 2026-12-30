import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/models/tailscale_status.dart';
import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/services/addon_catalog.dart';
import 'package:luci_mobile/services/addon_planner.dart';
import 'package:luci_mobile/services/tailscale_planner.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/addon_notifier.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/uci_mutation.dart';
import 'package:luci_mobile/utils/logger.dart';

/// Tailscale's state and peers, from luci-app-tailscale-community.
///
/// Kept up to date while the page is open, and read again whenever the page's
/// settings are. It is the daemon's live state, which changes without any
/// config changing, and trails one that does: after an apply the router still
/// has to start the daemon, and that to connect.
final tailscaleStatusProvider = FutureProvider.autoDispose<TailscaleStatus>((
  ref,
) async {
  final session = ref.watch(sessionProvider);
  final api = ref.watch(apiServiceProvider);
  await ref.watch(addonProvider(AddonCatalog.tailscale).future);
  if (session == null || api == null) {
    return const TailscaleStatus(state: TailscaleState.stopped);
  }
  try {
    return TailscaleStatus.fromJson(
      await api.tailscaleStatus(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
      ),
    );
  } finally {
    // Also after a failure, which the next answer then clears.
    if (ref.mounted) {
      final next = Timer(const Duration(seconds: 10), ref.invalidateSelf);
      ref.onDispose(next.cancel);
    }
  }
}, retry: (_, _) => null);

/// Whether this session reaches the router through Tailscale, so that
/// switching Tailscale off would cut the app off too.
final overTailscaleProvider = Provider<bool>((ref) {
  final session = ref.watch(sessionProvider);
  return session != null &&
      TailscalePlanner.isTailscaleAddress(session.ipAddress);
});

final tailscaleMutationsProvider = Provider<TailscaleMutations>(
  TailscaleMutations.new,
);

/// Changes Tailscale's exit node and switches it on and off.
class TailscaleMutations {
  TailscaleMutations(this.ref);

  final Ref ref;

  /// Routes this router's traffic through the peer at [address], or
  /// through none when it is empty.
  Future<ApplyOutcome?> setExitNode(
    AddonSection settings,
    String address, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) => _apply(
    TailscalePlanner.planExitNode(settings: settings, address: address),
    describe: 'Tailscale exit node',
    onPhase: onPhase,
  );

  /// Starts or stops the Tailscale daemon, and its autostart with it.
  ///
  /// As LuCI's page does it: the stop request is armed, or cleared, through
  /// `tailscale.set_service_enabled` first, then `service_enabled` goes
  /// through the rollback-protected apply. The app's reload handler does
  /// the rest after the commit, so a rollback restores `service_enabled`
  /// and the handler starts the daemon again.
  ///
  /// Throws when the stop request could not be armed: without it the
  /// handler only removes autostart and leaves the daemon running, and
  /// saying "off" then would be wrong.
  Future<ApplyOutcome?> setServiceEnabled(
    AddonSection settings,
    bool enabled, {
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    final session = ref.read(sessionProvider);
    final api = ref.read(apiServiceProvider);
    if (session == null || api == null) return null;

    try {
      await api.tailscaleSetServiceEnabled(
        session.ipAddress,
        session.sysauth,
        session.useHttps,
        enabled: enabled,
      );
    } catch (e, stack) {
      if (!enabled) rethrow;
      // Switching on needs no request: the handler drops a stale one
      // whenever the config says on.
      Logger.exception('Clearing the Tailscale stop request failed', e, stack);
    }
    return _apply(
      TailscalePlanner.planService(settings: settings, enabled: enabled),
      describe: 'Tailscale service',
      onPhase: onPhase,
    );
  }

  Future<ApplyOutcome?> _apply(
    List<UciOperation> ops, {
    required String describe,
    void Function(ApplyPhase phase, Duration remaining)? onPhase,
  }) async {
    final outcome = await applyUciOperations(
      ref,
      ops,
      describe: describe,
      onPhase: onPhase,
    );
    // The status is read again with it.
    if (ref.mounted) ref.invalidate(addonProvider(AddonCatalog.tailscale));
    return outcome;
  }
}
