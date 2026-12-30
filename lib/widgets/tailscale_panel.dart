import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/design/luci_design_system.dart';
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
import 'package:luci_mobile/widgets/platform_ui/vocabulary.dart';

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

  Future<void> _pickExitNode(
    List<AdaptiveFormChoice<String>> choices,
    String current,
  ) async {
    final address = await showAdaptiveFormSheet<String>(
      context: context,
      material: const AdaptiveFormMaterialPresentation.bottomSheet(
        useSafeArea: true,
      ),
      builder: (_) => _ExitNodeSheet(choices: choices, value: current),
    );
    // Null when the sheet was closed without choosing; none is empty.
    if (address == null || !mounted) return;
    await _setExitNode(address);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final status = ref.watch(tailscaleStatusProvider);
    final current = status.value;
    final enabled = widget.editable && !_busy;

    final serviceOn = TailscalePlanner.serviceEnabled(widget.settings);
    final configured = TailscalePlanner.exitNode(widget.settings);
    final choices = _exitNodeChoices(l10n, current, configured);
    // The choices come from the status; without it there are none.
    final canPick = enabled && current != null;

    final facts = [
      AdaptiveFormValueRow(
        label: l10n.tailscaleState,
        value: status.when(
          // Reading it again leaves the last answer in place.
          skipLoadingOnReload: true,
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
    ];

    if (PlatformUiCapabilities.isIOS) {
      return AdaptiveFormSection(
        header: l10n.addonTailscale,
        children: [
          ...facts,
          AdaptiveFormSwitch(
            label: l10n.tailscaleService,
            description: l10n.tailscaleServiceHelp,
            value: serviceOn,
            onChanged: enabled ? _setService : null,
          ),
          AdaptiveFormPicker<String>(
            label: l10n.tailscaleExitNode,
            value: configured,
            choices: choices,
            helper: l10n.tailscaleExitNodeHelp,
            onChanged: canPick
                ? (address) => _setExitNode(address ?? '')
                : null,
          ),
        ],
      );
    }

    // A card each, as the add-on's switches below are.
    final chosen = choices.firstWhere((choice) => choice.value == configured);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LuciCardStyles.standardCardWrapper(
          context: context,
          child: AdaptiveFormSection(materialGap: 12, children: facts),
        ),
        const SizedBox(height: LuciSpacing.sm),
        LuciCardStyles.standardCardWrapper(
          context: context,
          padding: EdgeInsets.zero,
          child: AdaptiveSwitchListTile(
            title: Text(l10n.tailscaleService),
            subtitle: Text(l10n.tailscaleServiceHelp),
            value: serviceOn,
            onChanged: enabled ? _setService : null,
          ),
        ),
        const SizedBox(height: LuciSpacing.sm),
        LuciCardStyles.standardCardWrapper(
          context: context,
          padding: EdgeInsets.zero,
          child: AdaptiveListTile(
            title: Text(l10n.tailscaleExitNode),
            subtitle: Text([chosen.label, ?chosen.subtitle].join(' • ')),
            trailing: const Icon(Icons.chevron_right),
            enabled: canPick,
            onTap: () => _pickExitNode(choices, configured),
          ),
        ),
      ],
    );
  }

  /// None, the nodes that offer themselves, and [configured] whatever it is.
  static List<AdaptiveFormChoice<String>> _exitNodeChoices(
    AppLocalizations l10n,
    TailscaleStatus? status,
    String configured,
  ) {
    final candidates = status?.exitNodeCandidates ?? const <TailscalePeer>[];
    return [
      AdaptiveFormChoice('', l10n.tailscaleExitNodeNone),
      for (final peer in candidates)
        if (peer.primaryAddress case final address?)
          AdaptiveFormChoice(
            address,
            peer.label,
            subtitle: peer.online
                ? l10n.tailscaleOnline
                : l10n.tailscaleOffline,
          ),
      // Chosen before, and not offered now: still shown for what it is.
      if (configured.isNotEmpty &&
          !candidates.any((p) => p.primaryAddress == configured))
        AdaptiveFormChoice(
          configured,
          status?.peerAt(configured)?.label ?? configured,
        ),
    ];
  }

  static String _stateLabel(AppLocalizations l10n, TailscaleState state) =>
      switch (state) {
        TailscaleState.running => l10n.tailscaleConnected,
        TailscaleState.needsLogin => l10n.tailscaleNeedsLogin,
        TailscaleState.stopped => l10n.tailscaleNotRunning,
        TailscaleState.notInstalled => l10n.tailscaleNotRunning,
      };
}

/// The exit nodes to choose from on Android, the current one checked. Pops
/// with the address of the one tapped, empty for none.
class _ExitNodeSheet extends StatelessWidget {
  const _ExitNodeSheet({required this.choices, required this.value});

  final List<AdaptiveFormChoice<String>> choices;
  final String value;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              LuciSpacing.md,
              0,
              LuciSpacing.md,
              LuciSpacing.sm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.tailscaleExitNode,
                  style: LuciTextStyles.cardTitle(context),
                ),
                const SizedBox(height: LuciSpacing.xs),
                Text(
                  l10n.tailscaleExitNodeHelp,
                  style: LuciTextStyles.cardSubtitle(context),
                ),
              ],
            ),
          ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              children: [
                for (final choice in choices)
                  AdaptiveListTile(
                    title: Text(choice.label),
                    subtitle: switch (choice.subtitle) {
                      final subtitle? => Text(subtitle),
                      null => null,
                    },
                    selected: choice.value == value,
                    trailing: choice.value == value
                        ? const Icon(Icons.check)
                        : null,
                    onTap: () => Navigator.of(context).pop(choice.value),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
