import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/l10n/app_localizations.dart';
import 'package:luci_mobile/l10n/failure_text.dart';
import 'package:luci_mobile/l10n/luci_localizations.dart';
import 'package:luci_mobile/models/tailscale_status.dart';
import 'package:luci_mobile/services/addon_planner.dart';
import 'package:luci_mobile/services/tailscale_planner.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/tailscale_notifier.dart';
import 'package:luci_mobile/utils/logger.dart';
import 'package:luci_mobile/widgets/luci_apply_progress.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';

/// Tailscale's own controls, above its switches: what it is doing now,
/// switching it on and off, and the exit node.
class TailscalePanel extends ConsumerStatefulWidget {
  const TailscalePanel({
    super.key,
    required this.settings,
    required this.editable,
  });

  /// luci-app-tailscale-community's `settings` section, as last read.
  final AddonSection settings;

  /// False while the page is saving, or when the feature is gated.
  final bool editable;

  @override
  ConsumerState<TailscalePanel> createState() => _TailscalePanelState();
}

class _TailscalePanelState extends ConsumerState<TailscalePanel> {
  bool _busy = false;

  Future<void> _run(
    Future<ApplyOutcome?> Function(ApplyProgress progress) work,
  ) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await runApply(context, work: work);
    } catch (e, stack) {
      Logger.exception('Tailscale change failed', e, stack);
      if (mounted) {
        AdaptiveSnackBar.show(
          context,
          message: apiErrorText(context, e),
          type: AdaptiveSnackBarType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setService(bool on) async {
    if (!on) {
      // Stopping is not something a rollback can always undo for this app:
      // over Tailscale the app is cut off before it can confirm anything.
      final l10n = context.l10n;
      final confirmed = await AdaptiveAlertDialog.confirm(
        context: context,
        title: l10n.tailscaleTurnOffTitle,
        message: ref.read(overTailscaleProvider)
            ? l10n.tailscaleTurnOffOverTailscale
            : l10n.tailscaleTurnOffMessage,
        confirmLabel: l10n.tailscaleTurnOff,
        cancelLabel: l10n.cancel,
        destructive: true,
      );
      if (!confirmed || !mounted) return;
    }
    await _run(
      (progress) => ref
          .read(tailscaleMutationsProvider)
          .setServiceEnabled(widget.settings, on, onPhase: progress.update),
    );
  }

  Future<void> _setExitNode(String address) async {
    final ops = TailscalePlanner.planExitNode(
      settings: widget.settings,
      address: address,
    );
    if (ops.isEmpty) return;
    await _run(
      (progress) => ref
          .read(tailscaleMutationsProvider)
          .setExitNode(widget.settings, address, onPhase: progress.update),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final status = ref.watch(tailscaleStatusProvider);
    final current = status.value;
    final enabled = widget.editable && !_busy;

    final configured = TailscalePlanner.exitNode(widget.settings);
    final candidates = current?.exitNodeCandidates ?? const <TailscalePeer>[];
    final choices = [
      AdaptiveFormChoice('', l10n.tailscaleExitNodeNone),
      for (final peer in candidates)
        if (peer.primaryAddress case final address?)
          AdaptiveFormChoice(address, _peerLabel(l10n, peer)),
      // Chosen before, and not offered now: still shown for what it is.
      if (configured.isNotEmpty &&
          !candidates.any((p) => p.primaryAddress == configured))
        AdaptiveFormChoice(
          configured,
          current?.peerAt(configured)?.label ?? configured,
        ),
    ];

    return AdaptiveFormSection(
      header: l10n.addonTailscale,
      children: [
        AdaptiveFormValueRow(
          label: l10n.tailscaleState,
          value: status.when(
            data: (s) => _stateLabel(l10n, s.state),
            error: (e, _) => apiErrorText(context, e),
            loading: () => l10n.loading,
          ),
        ),
        if (current?.address case final address?)
          AdaptiveFormValueRow(
            label: l10n.tailscaleAddress,
            value: address,
            selectable: true,
          ),
        if (current != null)
          AdaptiveFormValueRow(
            label: l10n.tailscaleExitNodeInUse,
            value: current.exitNodeInUse?.label ?? l10n.tailscaleExitNodeNone,
          ),
        AdaptiveFormSwitch(
          label: l10n.tailscaleService,
          description: l10n.tailscaleServiceHelp,
          value: TailscalePlanner.serviceEnabled(widget.settings),
          onChanged: enabled ? _setService : null,
        ),
        AdaptiveFormPicker<String>(
          // A new picker once the router has the choice: Android's dropdown
          // keeps its own selection, which a rolled-back apply must not.
          key: ValueKey(configured),
          label: l10n.tailscaleExitNode,
          value: configured,
          choices: choices,
          helper: l10n.tailscaleExitNodeHelp,
          // The choices come from the status; without it there are none.
          onChanged: enabled && current != null
              ? (address) => _setExitNode(address ?? '')
              : null,
        ),
      ],
    );
  }

  static String _peerLabel(AppLocalizations l10n, TailscalePeer peer) =>
      peer.online
      ? l10n.tailscalePeerOnline(peer.label)
      : l10n.tailscalePeerOffline(peer.label);

  static String _stateLabel(AppLocalizations l10n, TailscaleState state) =>
      switch (state) {
        TailscaleState.running => l10n.tailscaleConnected,
        TailscaleState.needsLogin => l10n.tailscaleNeedsLogin,
        TailscaleState.stopped => l10n.tailscaleNotRunning,
        TailscaleState.notInstalled => l10n.tailscaleNotRunning,
      };
}
