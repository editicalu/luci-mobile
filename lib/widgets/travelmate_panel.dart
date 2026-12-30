import 'dart:async';

import 'package:flutter/services.dart' show TextInputAction;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:luci_mobile/design/luci_design_system.dart';
import 'package:luci_mobile/l10n/failure_text.dart';
import 'package:luci_mobile/l10n/luci_localizations.dart';
import 'package:luci_mobile/models/travelmate_network.dart';
import 'package:luci_mobile/models/uci_change.dart';
import 'package:luci_mobile/screens/wifi_scan_screen.dart';
import 'package:luci_mobile/services/uci_changeset_service.dart';
import 'package:luci_mobile/state/app_state_provider.dart';
import 'package:luci_mobile/state/travelmate_notifier.dart';
import 'package:luci_mobile/utils/logger.dart';
import 'package:luci_mobile/widgets/luci_apply_progress.dart';
import 'package:luci_mobile/widgets/platform_ui/platform_ui.dart';
import 'package:luci_mobile/widgets/platform_ui/vocabulary.dart';

/// Writes a change to the router, and says how far that is.
typedef _Write = Future<ApplyOutcome?> Function(
  void Function(ApplyPhase phase, Duration remaining)? onPhase,
);

/// Travelmate's networks, above its switches: what the router is connected
/// to, the networks saved in it, and those in range to pick from.
class TravelmatePanel extends ConsumerStatefulWidget {
  const TravelmatePanel({super.key, required this.editable});

  /// False while the page is saving, or when the feature is gated.
  final bool editable;

  @override
  ConsumerState<TravelmatePanel> createState() => _TravelmatePanelState();
}

class _TravelmatePanelState extends ConsumerState<TravelmatePanel>
    with AutomaticKeepAliveClientMixin {
  bool _busy = false;

  /// The network Travelmate was asked to connect to, while that is awaited.
  TravelmateTarget? _target;

  /// Counts the attempts, so that a newer one ends the wait for an older.
  int _attempt = 0;

  /// The saved networks as reordered here, by section, until they are saved.
  List<String>? _order;

  // Scrolling to the switches below must not end the wait for a connection.
  @override
  bool get wantKeepAlive => true;

  bool get _enabled => widget.editable && !_busy;

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await work();
    } catch (e, stack) {
      Logger.exception('Travelmate change failed', e, stack);
      if (!mounted) return;
      _report(apiErrorText(context, e), AdaptiveSnackBarType.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _report(String message, AdaptiveSnackBarType type) =>
      AdaptiveSnackBar.show(
        context,
        message: message,
        type: type,
        duration: const Duration(seconds: 6),
      );

  /// Whether the router has taken [ops], which [write] writes. Without any
  /// there is nothing to show for it, unless something is wrong.
  Future<bool> _apply(List<UciOperation> ops, _Write write) async {
    final ApplyOutcome? outcome;
    if (ops.isEmpty) {
      outcome = await write(null);
      if (mounted && !(outcome?.succeeded ?? false)) {
        _report(
          applyOutcomeMessage(context, outcome),
          applyOutcomeType(outcome),
        );
      }
    } else {
      outcome = await runApply(
        context,
        work: (progress) => write(progress.update),
      );
    }
    return outcome?.succeeded ?? false;
  }

  /// Connects to [network], with a new [password] if there is one.
  Future<void> _connectSaved(
    TravelmateNetwork network, {
    String? password,
  }) => _run(() async {
    final mutations = ref.read(travelmateMutationsProvider);
    final plan = await mutations.planConnectSaved(network, password: password);
    if (!mounted) return;
    if (plan == null) {
      // Removed or changed elsewhere since the page was read.
      mutations.refresh();
      _report(context.l10n.changeFailed, AdaptiveSnackBarType.error);
      return;
    }
    final TravelmateTarget target = (radio: network.radio, ssid: network.ssid);
    final done = await _apply(
      plan.operations,
      (onPhase) => mutations.connect(target, plan, onPhase: onPhase),
    );
    if (!done) return;
    // Also when this page is gone: it switches the networks that are off for
    // this one on again.
    if (!mounted) {
      unawaited(mutations.follow(target));
      return;
    }
    _report(
      travelmateSwitchText(
        context.l10n,
        network.ssid,
        turnedOff: plan.turnedOff,
      ),
      AdaptiveSnackBarType.info,
    );
    unawaited(_follow(target));
  });

  Future<void> _changePassword(TravelmateNetwork network) async {
    final password = await showAdaptiveFormSheet<String>(
      context: context,
      builder: (_) => _PasswordForm(ssid: network.ssid),
    );
    if (password == null || !mounted) return;
    await _connectSaved(network, password: password);
  }

  Future<void> _connectNearby(
    TravelmateNearby nearby,
    List<Map<String, String>> radios,
  ) async {
    final mutations = ref.read(travelmateMutationsProvider);
    final target = await showWifiConnectSheet(
      context,
      network: nearby.network,
      radioDevices: radios,
      selectedRadio: nearby.radio,
    );
    if (target == null) return;
    await (mounted ? _follow(target) : mutations.follow(target));
  }

  Future<void> _follow(TravelmateTarget target) async {
    final attempt = ++_attempt;
    setState(() {
      _target = target;
      _order = null;
    });
    final outcome = await ref.read(travelmateMutationsProvider).follow(target);
    if (!mounted || attempt != _attempt) return;
    setState(() => _target = null);
    if (outcome == null) return;

    final l10n = context.l10n;
    final report = travelmateOutcomeReport(l10n, target.ssid, outcome);
    final saved = outcome.result == TravelmateResult.refused
        ? ref
              .read(travelmateSetupProvider)
              .value
              ?.networks
              .where(
                (network) =>
                    network.hasPassword &&
                    network.radio == target.radio &&
                    network.ssid == target.ssid,
              )
              .firstOrNull
        : null;
    AdaptiveSnackBar.show(
      context,
      message: report.message,
      type: report.type,
      // Time to reach for the button, when there is one.
      duration: Duration(seconds: saved == null ? 6 : 10),
      action: saved == null ? null : l10n.travelmateChangePassword,
      onActionPressed: saved == null
          ? null
          : () {
              if (mounted) unawaited(_changePassword(saved));
            },
    );
  }

  Future<void> _forget(TravelmateNetwork network) async {
    final l10n = context.l10n;
    final confirmed = await AdaptiveAlertDialog.confirm(
      context: context,
      title: l10n.travelmateForgetTitle(network.ssid),
      message: l10n.travelmateForgetMessage,
      confirmLabel: l10n.travelmateForget,
      cancelLabel: l10n.cancel,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    await _run(() async {
      final mutations = ref.read(travelmateMutationsProvider);
      // Empty when it is already gone, and the page does not show that yet.
      final ops = await mutations.planForget(network);
      if (!mounted) return;
      final done = await _apply(
        ops,
        (onPhase) => mutations.apply(ops, onPhase: onPhase),
      );
      if (done && mounted) setState(() => _order = null);
    });
  }

  Future<void> _saveOrder(List<String> order) => _run(() async {
    final mutations = ref.read(travelmateMutationsProvider);
    final ops = await mutations.planOrder(order);
    if (!mounted) return;
    final done = await _apply(
      ops,
      (onPhase) => mutations.apply(ops, onPhase: onPhase),
    );
    if (done && mounted) setState(() => _order = null);
  });

  /// [saved] in the order chosen here. Networks that came or went since are
  /// left where the router has them.
  List<TravelmateNetwork> _ordered(List<TravelmateNetwork> saved) {
    final order = _order;
    if (order == null || order.length != saved.length) return saved;
    final bySection = {for (final n in saved) n.section: n};
    final ordered = [for (final section in order) ?bySection[section]];
    return ordered.length == saved.length ? ordered : saved;
  }

  void _move(List<TravelmateNetwork> networks, int from, int to) {
    final order = [for (final network in networks) network.section];
    order.insert(to, order.removeAt(from));
    setState(() => _order = order);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = context.l10n;
    final setup = ref.watch(travelmateSetupProvider);
    final current = setup.value;

    if (current == null) {
      return _Section(
        header: l10n.travelmateConnection,
        children: [_waiting(setup)],
      );
    }
    // The switch as saved, not as it may stand unsaved below.
    if (!current.enabled || current.uplinkInterface == null) {
      return _Section(
        header: l10n.travelmateConnection,
        children: [
          _Note(
            current.uplinkInterface == null
                ? l10n.travelmateNotSetUp
                : l10n.travelmateIsOff,
          ),
        ],
      );
    }

    final status = ref.watch(travelmateStatusProvider);
    final nearby = ref.watch(travelmateNearbyProvider);
    final devices = ref.read(appStateProvider).getAvailableRadioDevices();
    final radios = [
      for (final device in devices)
        if (current.radios.contains(device['radioName'])) device,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Section(
          header: l10n.travelmateConnection,
          children: _connection(status),
        ),
        _savedNetworks(
          current.networks,
          radios,
          status: status.value,
          nearby: nearby.value ?? const [],
        ),
        _nearbyNetworks(nearby, current.networks, radios),
      ],
    );
  }

  /// In place of a value the router has not given: that it is on its way, or
  /// why it is not.
  Widget _waiting(AsyncValue<Object?> value) {
    final error = value.error;
    if (error != null) return _Note(apiErrorText(context, error));
    return _Progress(context.l10n.loading);
  }

  List<Widget> _connection(AsyncValue<TravelmateStatus> status) {
    final l10n = context.l10n;
    final target = _target;
    if (target != null) {
      return [_Progress(l10n.connectingToNetwork(target.ssid))];
    }
    final current = status.value;
    if (current == null) return [_waiting(status)];
    final ssid = current.ssid;
    if (ssid == null) return [_Note(l10n.travelmateNotConnected)];
    if (!current.connected) return [_Note(l10n.connectingToNetwork(ssid))];

    final signal = current.signal;
    final address = current.address;
    return [
      AdaptiveFormValueRow(label: l10n.network, value: ssid),
      if (signal != null)
        AdaptiveFormValueRow(label: l10n.signal, value: '$signal dBm'),
      if (address != null)
        AdaptiveFormValueRow(
          label: l10n.ipAddress,
          value: address,
          selectable: true,
        ),
    ];
  }

  Widget _savedNetworks(
    List<TravelmateNetwork> saved,
    List<Map<String, String>> radios, {
    required TravelmateStatus? status,
    required List<TravelmateNearby> nearby,
  }) {
    final l10n = context.l10n;
    final networks = _ordered(saved);
    final order = identical(networks, saved) ? null : _order;

    bool sameRadio(int a, int b) =>
        b >= 0 && b < networks.length && networks[a].radio == networks[b].radio;

    return _Section(
      header: l10n.travelmateSavedNetworks,
      footer: networks.length > 1 ? l10n.travelmateOrderHelp : null,
      children: [
        if (networks.isEmpty) _Note(l10n.travelmateNoSavedNetworks),
        for (final (i, network) in networks.indexed)
          _SavedNetworkTile(
            network: network,
            band: _band(radios, network.radio),
            inUse:
                status != null && status.connected && network.isUsedIn(status),
            signal: _signalOf(network, status, nearby),
            enabled: _enabled,
            onTap: () => _connectSaved(network),
            onChangePassword: network.hasPassword
                ? () => _changePassword(network)
                : null,
            onForget: () => _forget(network),
            onMoveUp: sameRadio(i, i - 1)
                ? () => _move(networks, i, i - 1)
                : null,
            onMoveDown: sameRadio(i, i + 1)
                ? () => _move(networks, i, i + 1)
                : null,
          ),
        if (order != null) ...[
          _Action(
            label: l10n.travelmateSaveOrder,
            onPressed: _enabled ? () => _saveOrder(order) : null,
          ),
          _Action(
            label: l10n.cancel,
            onPressed: _enabled ? () => setState(() => _order = null) : null,
          ),
        ],
      ],
    );
  }

  Widget _nearbyNetworks(
    AsyncValue<List<TravelmateNearby>> nearby,
    List<TravelmateNetwork> saved,
    List<Map<String, String>> radios,
  ) {
    final l10n = context.l10n;
    // A saved one is listed above, and connects without its password there.
    final networks = [
      for (final found in nearby.value ?? const <TravelmateNearby>[])
        if (!saved.any((network) => _covers(network, found))) found,
    ];
    final scanning = nearby.isLoading;

    return _Section(
      header: l10n.availableNetworks,
      children: [
        for (final found in networks)
          WifiNetworkTile(
            network: found.network,
            margin: EdgeInsets.zero,
            onTap: _enabled ? () => _connectNearby(found, radios) : null,
          ),
        if (scanning)
          _Progress(l10n.scanningNetworks)
        else ...[
          if (nearby.hasError)
            _Note(l10n.scanFailed(apiErrorText(context, nearby.error!)))
          else if (networks.isEmpty)
            _Note(l10n.noNetworksFound),
          _Action(
            label: l10n.scanNetworks,
            onPressed: _enabled
                ? () => ref.invalidate(travelmateNearbyProvider)
                : null,
          ),
        ],
      ],
    );
  }

  static bool _covers(TravelmateNetwork network, TravelmateNearby found) =>
      network.covers(
        radio: found.radio,
        ssid: found.network.ssid,
        bssid: found.network.bssid,
      );

  static int? _signalOf(
    TravelmateNetwork network,
    TravelmateStatus? status,
    List<TravelmateNearby> nearby,
  ) {
    if (status != null && network.isUsedIn(status)) {
      if (status.signal case final signal?) return signal;
    }
    for (final found in nearby) {
      if (_covers(network, found)) return found.network.signal;
    }
    return null;
  }

  static String _band(List<Map<String, String>> radios, String radio) {
    for (final device in radios) {
      final band = device['band'] ?? '';
      if (device['radioName'] == radio && band.isNotEmpty) return band;
    }
    return radio;
  }
}

/// Asks for a new password for a saved network, and pops with it.
class _PasswordForm extends StatefulWidget {
  const _PasswordForm({required this.ssid});

  final String ssid;

  @override
  State<_PasswordForm> createState() => _PasswordFormState();
}

class _PasswordFormState extends State<_PasswordForm> {
  final _password = TextEditingController();
  bool _obscure = true;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  bool get _valid => _password.text.length >= 8;

  void _submit() {
    if (_valid) Navigator.of(context).pop(_password.text);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final tooShort = _password.text.isNotEmpty && !_valid;
    return AdaptiveFormSheet(
      title: l10n.travelmateChangePassword,
      subtitle: widget.ssid,
      cancelLabel: l10n.cancel,
      confirmLabel: l10n.connect,
      onConfirm: _valid ? _submit : null,
      grouped: true,
      child: AdaptiveFormSection(
        children: [
          AdaptiveFormTextField(
            label: l10n.newPassword,
            controller: _password,
            obscureText: _obscure,
            autocorrect: false,
            enableSuggestions: false,
            autofocus: true,
            error: tooShort ? l10n.passwordLengthError : null,
            textInputAction: TextInputAction.go,
            suffix: AdaptiveObscureToggle(
              obscured: _obscure,
              semanticLabel: _obscure ? l10n.showPassword : l10n.hidePassword,
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
    );
  }
}

/// A network Travelmate has saved: tap to connect, and a menu to change its
/// password, move it or forget it.
class _SavedNetworkTile extends StatelessWidget {
  const _SavedNetworkTile({
    required this.network,
    required this.band,
    required this.inUse,
    required this.signal,
    required this.enabled,
    required this.onTap,
    required this.onChangePassword,
    required this.onForget,
    required this.onMoveUp,
    required this.onMoveDown,
  });

  final TravelmateNetwork network;
  final String band;
  final bool inUse;

  /// In dBm, or null when it was not found nearby.
  final int? signal;
  final bool enabled;
  final VoidCallback onTap;

  /// Null for a network without a password to change.
  final VoidCallback? onChangePassword;
  final VoidCallback onForget;

  /// Null where there is no place to move to: Travelmate goes by the order
  /// within a radio only.
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final subtitle = [
      if (inUse) l10n.travelmateConnected,
      if (!network.enabled) l10n.off,
      band,
      if (signal != null) '$signal dBm',
    ].join(' • ');
    final icon = WifiSignalIcon(signal: signal, hasLock: network.secured);
    // The one in use has nothing to switch to.
    final onTap = enabled && !inUse ? this.onTap : null;

    if (PlatformUiCapabilities.isIOS) {
      return AdaptiveListRow(
        leading: icon,
        title: network.ssid,
        subtitle: subtitle,
        selected: inUse,
        onTap: onTap,
        actions: [_menu(context)],
      );
    }
    return LuciCardStyles.standardCardWrapper(
      context: context,
      isSelected: inUse,
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.fromLTRB(LuciSpacing.md, 12, 4, 12),
      onTap: onTap,
      child: Row(
        children: [
          icon,
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  network.ssid,
                  style: LuciTextStyles.cardTitle(context),
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(subtitle, style: LuciTextStyles.cardSubtitle(context)),
              ],
            ),
          ),
          _menu(context),
        ],
      ),
    );
  }

  Widget _menu(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return AdaptivePopupMenuButton.icon<VoidCallback>(
      icon: PlatformUiCapabilities.isIOS ? 'ellipsis' : Icons.more_vert,
      semanticLabel: l10n.more,
      enabled: enabled,
      iconColor: PlatformUiCapabilities.isIOS
          ? scheme.primary
          : scheme.onSurfaceVariant,
      buttonStyle: PopupButtonStyle.plain,
      items: [
        if (onMoveUp != null)
          AdaptivePopupMenuItem<VoidCallback>(
            label: l10n.travelmateMoveUp,
            value: onMoveUp,
            icon: Icons.arrow_upward_rounded,
          ),
        if (onMoveDown != null)
          AdaptivePopupMenuItem<VoidCallback>(
            label: l10n.travelmateMoveDown,
            value: onMoveDown,
            icon: Icons.arrow_downward_rounded,
          ),
        if (onChangePassword != null)
          AdaptivePopupMenuItem<VoidCallback>(
            label: l10n.travelmateChangePassword,
            value: onChangePassword,
            icon: Icons.key,
          ),
        AdaptivePopupMenuItem<VoidCallback>(
          label: l10n.travelmateForget,
          value: onForget,
          icon: Icons.delete_outline,
          isDestructive: true,
        ),
      ],
      onSelected: (_, item) => item.value!(),
    );
  }
}

/// A titled group: grouped rows on iOS, a heading over cards on Android.
class _Section extends StatelessWidget {
  const _Section({required this.header, required this.children, this.footer});

  final String header;
  final String? footer;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final footer = this.footer;
    if (PlatformUiCapabilities.isIOS) {
      return AdaptiveFormSection(
        header: header,
        footer: footer,
        children: children,
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: LuciSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(header, style: LuciTextStyles.sectionHeader(context)),
          if (footer != null)
            Text(footer, style: LuciTextStyles.cardSubtitle(context)),
          for (final child in children) ...[
            const SizedBox(height: LuciSpacing.sm),
            child,
          ],
        ],
      ),
    );
  }
}

/// A sentence in place of rows.
class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: PlatformUiCapabilities.isIOS
        ? const EdgeInsets.symmetric(horizontal: 16, vertical: 12)
        : EdgeInsets.zero,
    child: Text(text, style: LuciTextStyles.detailValue(context)),
  );
}

/// Something under way, and what.
class _Progress extends StatelessWidget {
  const _Progress(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: PlatformUiCapabilities.isIOS
        ? const EdgeInsets.symmetric(horizontal: 16, vertical: 12)
        : const EdgeInsets.symmetric(vertical: LuciSpacing.xs),
    child: Row(
      children: [
        const SizedBox.square(
          dimension: 20,
          child: AdaptiveProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(width: 12),
        Expanded(child: Text(text, style: LuciTextStyles.detailValue(context))),
      ],
    ),
  );
}

/// What a section offers to do: a row on iOS, a button on Android.
class _Action extends StatelessWidget {
  const _Action({required this.label, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => PlatformUiCapabilities.isIOS
      ? AdaptiveFormButtonRow(label: label, onPressed: onPressed)
      : AdaptiveButton(
          onPressed: onPressed,
          label: label,
          style: AdaptiveButtonStyle.tinted,
        );
}
