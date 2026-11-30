import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dynamite_app/models/bt_scan.dart' show BtLinkState;

import 'package:dynamite_app/screens/devices_tab.dart'
    show
        InactiveRowMood,
        InactiveRowVisual,
        inactiveRowVisual,
        presentedActiveDeviceId;
import 'package:dynamite_app/services/ble_link_manager.dart'
    show
        BleLinkManager,
        ConnectFailureKind,
        ConnectRefused,
        Disconnected,
        SetupFailed;
import 'package:dynamite_app/status_colors.dart' show StatusColors;

/// Tests for [inactiveRowVisual], the inactive device row's full presentation
/// mapping (icon/colors/subtitle + the mood that drives stale-last ordering).
/// The mood priority is the point: a reconnect-settle window outranks history;
/// otherwise staleness also applies to failures so old failed rows dim and sink.
void main() {
  const status = StatusColors.light;
  final colors = ColorScheme.fromSeed(seedColor: Colors.blue);
  // Fixed reference clock; ages are computed backwards from it.
  final now = DateTime(2026, 7, 22, 12).millisecondsSinceEpoch;
  final staleMs = BleLinkManager.deviceStaleAfter.inMilliseconds;

  InactiveRowVisual row({
    int? scanRssi,
    int? scanTs,
    int? lastAliveMs,
    bool supportsScanRssi = true,
    String? reconnectHint,
    String? failureHint,
  }) => inactiveRowVisual(
    scanRssi: scanRssi,
    scanTs: scanTs,
    lastAliveMs: lastAliveMs,
    nowMs: now,
    supportsScanRssi: supportsScanRssi,
    reconnectHint: reconnectHint,
    failureHint: failureHint,
    status: status,
    colors: colors,
  );

  group('mood priority', () {
    test(
      'a reconnect hint outranks a failure hint and is not an error look',
      () {
        // Both records can coexist (an unexpected drop with a reason string,
        // then its reconnect embargo on web); the transient explanation of the
        // disabled Connect button wins, with the link "in flight" color.
        final v = row(
          lastAliveMs: now - 1000,
          reconnectHint: 'Waiting after disconnect…',
          failureHint: "Couldn't connect",
        );
        expect(v.mood, InactiveRowMood.normal);
        expect(v.icon, Icons.bluetooth_searching);
        expect(v.iconColor, status.linkActive);
        expect(v.subtitle, 'Waiting after disconnect…');
        expect(v.subtitleColor, isNull);
      },
    );

    test('a stale failure keeps its text but uses the dim stale treatment', () {
      final v = row(lastAliveMs: now - 60000, failureHint: "Couldn't connect");
      expect(v.mood, InactiveRowMood.stale);
      expect(v.icon, Icons.error_outline);
      expect(v.subtitle, "Couldn't connect");
      final dim = colors.onSurface.withValues(alpha: 0.38);
      expect(v.iconColor, dim);
      expect(v.subtitleColor, dim);
      expect(v.cardColor, colors.surfaceContainerHighest);
      expect(v.titleColor, dim);
    });

    test('a fresh failure keeps the error treatment', () {
      final v = row(lastAliveMs: now - 1000, failureHint: "Couldn't connect");
      expect(v.mood, InactiveRowMood.failed);
      expect(v.icon, Icons.error_outline);
      expect(v.iconColor, colors.error);
      expect(v.subtitle, "Couldn't connect");
      expect(v.subtitleColor, colors.error);
      expect(v.cardColor, isNull);
      expect(v.titleColor, isNull);
    });

    test('a stale row without a failure is de-emphasized', () {
      final v = row(scanRssi: -58, lastAliveMs: now - staleMs - 1);
      expect(v.mood, InactiveRowMood.stale);
      expect(v.icon, Icons.bluetooth);
      // The card tint is the scheme's de-emphasized surface — and crucially
      // NOT the default card color, so the stale card reads as distinct.
      expect(v.cardColor, colors.surfaceContainerHighest);
      expect(v.cardColor, isNot(colors.surface));
      expect(v.titleColor, isNotNull);
      expect(v.subtitleColor, isNotNull);
      // The aged RSSI stays suppressed; the age text carries through.
      expect(v.subtitle, startsWith('Last seen'));
    });

    test('a fresh row gets the normal look', () {
      final v = row(scanRssi: -58, scanTs: now - 3000, lastAliveMs: now - 3000);
      expect(v.mood, InactiveRowMood.normal);
      expect(v.iconColor, colors.outline);
      expect(v.subtitle, 'RSSI: -58 dBm');
      expect(v.cardColor, isNull);
      expect(v.titleColor, isNull);
      expect(v.subtitleColor, isNull);
    });

    test('a just-disconnected row (fresh stamp, old advert) keeps the '
        'normal look and shows the age, not the aged RSSI', () {
      final v = row(
        scanRssi: -58,
        scanTs: now - 60000,
        lastAliveMs: now - 1000,
      );
      expect(v.mood, InactiveRowMood.normal);
      expect(v.subtitle, 'Last seen just now');
      // No de-emphasis: the device was provably alive a second ago.
      expect(v.cardColor, isNull);
      expect(v.titleColor, isNull);
      expect(v.subtitleColor, isNull);
    });

    test('exactly at the stale boundary is still normal', () {
      expect(row(lastAliveMs: now - staleMs).mood, InactiveRowMood.normal);
    });
  });

  group('failed-close row presentation', () {
    test('refused and failed-setup links leave the active row immediately', () {
      for (final outcome in [
        const ConnectRefused(ConnectFailureKind.failed),
        const SetupFailed('bad constants'),
      ]) {
        expect(
          presentedActiveDeviceId(
            activeDeviceId: 'device',
            linkState: BtLinkState.disconnecting,
            outcome: outcome,
          ),
          isEmpty,
        );
      }
    });

    test('ordinary closing and non-closing states stay active', () {
      String present(BtLinkState state, Disconnected? outcome) =>
          presentedActiveDeviceId(
            activeDeviceId: 'device',
            linkState: state,
            outcome: outcome,
          );
      expect(
        present(BtLinkState.disconnecting, const Disconnected('dropped')),
        'device',
      );
      expect(present(BtLinkState.disconnecting, null), 'device');
      expect(
        present(
          BtLinkState.connecting,
          const Disconnected('from an earlier link'),
        ),
        'device',
      );
    });
  });
}
