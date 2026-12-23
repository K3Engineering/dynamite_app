import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../services/firmware_update_service.dart';
import '../status_colors.dart';

/// The "firmware update available" action, shown on the two
/// [StatusColors.stateContainer] surfaces: the Live status bar and the connected
/// Devices row. Represents [FirmwareUpdateService.checkState] directly — it
/// renders nothing unless the connected device's release check found a
/// difference, so it appears and disappears with the state (no dismissal, no
/// one-shot event).
///
/// [onReview] opens the update screen. The target tag comes from the check, so
/// the line reads "Firmware update available · v1.2.3".
class FirmwareUpdateNotice extends StatelessWidget {
  const new({super.key, required this.onReview});

  final VoidCallback onReview;

  @override
  Widget build(BuildContext context) {
    final tag = context.select<FirmwareUpdateService, String?>((service) {
      final state = service.checkState;
      return state is CheckOk && state.result.differsFromDevice
          ? state.result.target!.tag
          : null;
    });
    if (tag == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final foreground = theme.extension<StatusColors>()!.stateContainer;
    return Semantics(
      button: true,
      label: 'Firmware update available',
      hint: 'Double-tap to review',
      child: Padding(
        padding: const EdgeInsets.only(top: 4),
        // The visible badge is compact; the transparent InkWell keeps a
        // 48 px tap target around it.
        child: Material(
          type: .transparency,
          child: InkWell(
            onTap: onReview,
            borderRadius: BorderRadius.circular(4),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Align(
                widthFactor: 1,
                heightFactor: 1,
                child: Material(
                  // stateContainer on a normal surface is readable in both themes;
                  // white is not on the dark theme's light-teal connected surface.
                  color: theme.colorScheme.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                  clipBehavior: .antiAlias,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    child: Row(
                      mainAxisSize: .min,
                      children: [
                        Icon(
                          Icons.system_update_alt,
                          size: 16,
                          color: foreground,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            'Firmware update available · $tag',
                            overflow: .ellipsis,
                            style: TextStyle(
                              color: foreground,
                              fontSize: 12,
                              fontWeight: .w600,
                            ),
                          ),
                        ),
                        Icon(Icons.chevron_right, size: 18, color: foreground),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
