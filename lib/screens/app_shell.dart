import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../services/app_events.dart';
import '../services/ble_link_manager.dart';
import '../services/device_freshness_ticker.dart';
import '../widgets/snackbars.dart';
import '../widgets/wide_layout.dart';
import 'live_tab.dart';
import 'sessions_tab.dart';
import 'tests_tab.dart';
import 'devices_tab.dart';
import 'settings_tab.dart';

/// Root scaffold holding the five tabs: a bottom `NavigationBar` on narrow
/// screens, a side `NavigationRail` at [kWideLayoutWidth] and above.
///
/// The single consumer of [AppEvents]: one-shot service notices surface here as
/// SnackBars, independent of which tab is mounted. The Devices-tab visibility
/// poke lives here because the IndexedStack keeps every tab mounted, so a tab's
/// own initState/dispose never sees visibility changes.
class AppShell extends StatefulWidget {
  const new({super.key});

  @override
  State<AppShell> createState() => AppShellState();
}

class AppShellState extends State<AppShell> {
  int _currentIndex = 0;
  StreamSubscription<AppEvent>? _eventsSub;
  final _devicesKey = GlobalKey<DevicesTabState>();

  /// App-lifetime ticker for the tab-visibility poke; captured in [initState].
  late final DeviceFreshnessTicker _freshness = context
      .read<DeviceFreshnessTicker>();

  /// universal_ble has no Android permission-change event, so returning from
  /// Settings is the app-driven re-check point.
  late final AppLifecycleListener _appLifecycle;

  static const _tabs = [
    _TabDef(icon: Icons.show_chart, label: 'Live'),
    _TabDef(icon: Icons.speed, label: 'Tests'),
    _TabDef(icon: Icons.folder_open, label: 'Sessions'),
    _TabDef(icon: Icons.bluetooth, label: 'Devices'),
    _TabDef(icon: Icons.settings, label: 'Settings'),
  ];

  @override
  void initState() {
    super.initState();
    _appLifecycle = AppLifecycleListener(
      onResume: () =>
          unawaited(context.read<BleLinkManager>().refreshPermissionState()),
    );
    _eventsSub = context.read<AppEvents>().stream.listen(_onAppEvent);
    _onTabActivated(_currentIndex);
  }

  @override
  void dispose() {
    _appLifecycle.dispose();
    unawaited(_eventsSub?.cancel());
    super.dispose();
  }

  void _onAppEvent(AppEvent event) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    switch (event) {
      case BleDisconnectTimeout(:final deviceName):
        showErrorSnackBar(messenger, '$deviceName didn\'t disconnect cleanly.');
      case BleConnectionFailed(:final deviceName):
        showErrorSnackBar(messenger, "Couldn't set up $deviceName. Try again.");
      case BleConnectionLost(:final deviceName):
        showErrorSnackBar(messenger, 'Connection to $deviceName lost.');
      case RecordingStorageError(:final error):
        showErrorSnackBar(
          messenger,
          'Recording stopped — storage error: $error',
          persist: true,
        );
      case RigEditsDiscarded():
        showErrorSnackBar(
          messenger,
          'Disconnected — unsaved load cell changes were discarded.',
        );
      case FirmwareFlashVerified(:final describe):
        showNoticeSnackBar(
          messenger,
          'Update applied — now running $describe.',
        );
    }
  }

  /// Navigate to a specific tab programmatically (passed to the tabs as
  /// navigation callbacks, e.g. the Live tab's "Connect a device" action).
  void switchToTab(int index) {
    if (index < 0 || index >= _tabs.length || index == _currentIndex) return;
    setState(() => _currentIndex = index);
    _onTabActivated(index);
  }

  /// Jump to the Devices tab.
  void goToDevices() => switchToTab(3);

  /// Jump to the Devices tab's load-cells section.
  void goToLoadCells() {
    switchToTab(3);
    _devicesKey.currentState?.scrollToLoadCells();
  }

  /// Tab-activation side effects, driven from here (the owner of the tab
  /// index) so the tabs themselves stay stateless:
  ///  * Devices tab visible: start the on-screen-only device-row freshness
  ///    poke (see [DeviceFreshnessTicker.setVisible]). RSSI polling is NOT
  ///    started here — it runs for the link's whole streaming lifetime
  ///    regardless of which tab is visible.
  void _onTabActivated(int index) {
    _freshness.setVisible(index == 3);
  }

  @override
  Widget build(BuildContext context) {
    final useRail = MediaQuery.sizeOf(context).width >= kWideLayoutWidth;
    return Scaffold(
      body: Row(
        children: [
          if (useRail)
            NavigationRail(
              selectedIndex: _currentIndex,
              onDestinationSelected: switchToTab,
              labelType: .all,
              destinations: [
                for (final tab in _tabs)
                  NavigationRailDestination(
                    icon: Icon(tab.icon),
                    label: Text(tab.label),
                  ),
              ],
            ),
          Expanded(
            child: IndexedStack(
              index: _currentIndex,
              children: [
                LiveTab(
                  onGoToDevices: goToDevices,
                  onGoToLoadCells: goToLoadCells,
                ),
                const TestsTab(),
                const SessionsTab(),
                DevicesTab(key: _devicesKey),
                const SettingsTab(),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: useRail
          ? null
          : NavigationBar(
              selectedIndex: _currentIndex,
              onDestinationSelected: switchToTab,
              destinations: [
                for (final tab in _tabs)
                  NavigationDestination(icon: Icon(tab.icon), label: tab.label),
              ],
            ),
    );
  }
}

class _TabDef {
  const new({required this.icon, required this.label});
  final IconData icon;
  final String label;
}
