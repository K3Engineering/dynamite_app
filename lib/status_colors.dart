import 'package:material_ui/material_ui.dart';
import 'package:meta/meta.dart';

/// Semantic status colors that [ColorScheme] doesn't provide.
///
/// Registered on both app themes in `app_theme.dart`; read via
/// `Theme.of(context).extension<StatusColors>()!`.
@immutable
class StatusColors extends ThemeExtension<StatusColors> {
  const new({
    required this.stateContainer,
    required this.onStateContainer,
    required this.stateAccent,
    required this.linkActive,
    required this.linkConnected,
    required this.onConnectedWarning,
    required this.warningContainer,
    required this.onWarningContainer,
    required this.overFullScaleContainer,
    required this.onOverFullScaleContainer,
  });

  /// Prominent device-state surfaces: the connected row/banner and the
  /// firmware-update card. Independent of [ColorScheme.primary], which owns
  /// action styling.
  final Color stateContainer;
  final Color onStateContainer;

  /// Firmware-update affordances on [stateContainer].
  final Color stateAccent;

  /// A link transition is in flight: scanning, connecting, post-connect
  /// setup, disconnecting, or a device inside its reconnect-settle window.
  final Color linkActive;

  /// The link is up and usable (streaming).
  final Color linkConnected;

  /// Warning content on a [stateContainer] surface.
  final Color onConnectedWarning;

  /// Attention (not alarm) container/content pair: a state the user set that
  /// must not be forgotten — monitoring paused. Distinct from error red,
  /// which recording owns.
  final Color warningContainer;
  final Color onWarningContainer;

  /// Capacity-warning cell colors. Unlike [warningContainer], these describe
  /// the exact cell surface, so their content color always matches what is
  /// painted rather than a source color later blended with the background.
  final Color overFullScaleContainer;
  final Color onOverFullScaleContainer;

  static const StatusColors light = StatusColors(
    stateContainer: Color(0xFF455A64),
    onStateContainer: Colors.white,
    stateAccent: Color(0xFF89B2C5),
    linkActive: Colors.lightBlue,
    linkConnected: Colors.blueAccent,
    onConnectedWarning: Color(0xFFFF8A80), // redAccent 100
    warningContainer: Color(0xFFFFB300), // amber 600
    onWarningContainer: Colors.black,
    overFullScaleContainer: Color(0xFFFFCA28),
    onOverFullScaleContainer: Colors.black,
  );

  static const StatusColors dark = StatusColors(
    stateContainer: Color.fromARGB(255, 103, 155, 179),
    onStateContainer: Colors.white,
    stateAccent: Color(0xFF89B2C5),
    linkActive: Color(0xFF81D4FA), // lightBlue 300
    linkConnected: Color(0xFF82B1FF), // blueAccent 100
    // TODO: Red 400 has only 1.15:1 contrast against this light-teal
    // stateContainer.
    onConnectedWarning: Color(0xFFEF5350), // red 400
    warningContainer: Color(0xFFFFCA28), // amber 400
    onWarningContainer: Colors.black,
    overFullScaleContainer: Color(0xFFFFCA28), // amber 400
    onOverFullScaleContainer: Colors.black,
  );

  @useResult
  @override
  StatusColors copyWith({
    Color? stateContainer,
    Color? onStateContainer,
    Color? stateAccent,
    Color? linkActive,
    Color? linkConnected,
    Color? onConnectedWarning,
    Color? warningContainer,
    Color? onWarningContainer,
    Color? overFullScaleContainer,
    Color? onOverFullScaleContainer,
  }) => StatusColors(
    stateContainer: stateContainer ?? this.stateContainer,
    onStateContainer: onStateContainer ?? this.onStateContainer,
    stateAccent: stateAccent ?? this.stateAccent,
    linkActive: linkActive ?? this.linkActive,
    linkConnected: linkConnected ?? this.linkConnected,
    onConnectedWarning: onConnectedWarning ?? this.onConnectedWarning,
    warningContainer: warningContainer ?? this.warningContainer,
    onWarningContainer: onWarningContainer ?? this.onWarningContainer,
    overFullScaleContainer:
        overFullScaleContainer ?? this.overFullScaleContainer,
    onOverFullScaleContainer:
        onOverFullScaleContainer ?? this.onOverFullScaleContainer,
  );

  @override
  StatusColors lerp(ThemeExtension<StatusColors>? other, double t) {
    if (other is! StatusColors) return this;
    return StatusColors(
      stateContainer: Color.lerp(stateContainer, other.stateContainer, t)!,
      onStateContainer: Color.lerp(
        onStateContainer,
        other.onStateContainer,
        t,
      )!,
      stateAccent: Color.lerp(stateAccent, other.stateAccent, t)!,
      linkActive: Color.lerp(linkActive, other.linkActive, t)!,
      linkConnected: Color.lerp(linkConnected, other.linkConnected, t)!,
      onConnectedWarning: Color.lerp(
        onConnectedWarning,
        other.onConnectedWarning,
        t,
      )!,
      warningContainer: Color.lerp(
        warningContainer,
        other.warningContainer,
        t,
      )!,
      onWarningContainer: Color.lerp(
        onWarningContainer,
        other.onWarningContainer,
        t,
      )!,
      overFullScaleContainer: Color.lerp(
        overFullScaleContainer,
        other.overFullScaleContainer,
        t,
      )!,
      onOverFullScaleContainer: Color.lerp(
        onOverFullScaleContainer,
        other.onOverFullScaleContainer,
        t,
      )!,
    );
  }
}
