import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models/derived_channel.dart';
import '../models/device_profile.dart';
import '../services/derived_channels.dart';
import '../services/rig_state.dart';

/// The rig's math-channel setup (see `derived_channel.dart`). UX prototype
/// of the future device-KVS-backed config: edits hit [DerivedChannels] —
/// in-memory, so nothing here survives a restart yet.
class MathChannelsSection extends StatelessWidget {
  const new({super.key});

  /// Corner positions of the plate profile, in [MathProfile.forcePlate]
  /// corner order [TL, TR, BL, BR].
  static const _cornerNames = [
    'Top-left',
    'Top-right',
    'Bottom-left',
    'Bottom-right',
  ];

  /// Set corner [pos] to hardware channel [ch]; the channel's previous
  /// corner takes [pos]'s old channel (a swap), so an invalid permutation
  /// is unrepresentable.
  void _pickCorner(List<int> corners, int pos, int ch) {
    final next = [...corners];
    next[next.indexOf(ch)] = next[pos];
    next[pos] = ch;
    DerivedChannels.instance.setProfile(MathProfile.forcePlate(next));
  }

  @override
  Widget build(BuildContext context) {
    final titles = context.watch<RigState>().channelTitles;
    return ListenableBuilder(
      listenable: DerivedChannels.instance,
      builder: (context, _) {
        final profile = DerivedChannels.instance.profile;
        final corners = profile.plateCorners;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('None')),
                ButtonSegment(value: true, label: Text('Force plate')),
              ],
              selected: {corners != null},
              showSelectedIcon: false,
              onSelectionChanged: (selection) =>
                  DerivedChannels.instance.setProfile(
                    selection.first
                        ? MathProfile.forcePlate(const [0, 1, 2, 3])
                        : MathProfile.none(),
                  ),
            ),
            if (corners != null) ...[
              const SizedBox(height: 8),
              Text(
                'Which channel sits at each plate corner',
                style: Theme.of(context).textTheme.labelMedium,
              ),
              const SizedBox(height: 4),
              for (final (pos, name) in _cornerNames.indexed)
                Row(
                  children: [
                    SizedBox(width: 84, child: Text(name)),
                    Expanded(
                      child: DropdownButton<int>(
                        isExpanded: true,
                        value: corners[pos],
                        items: [
                          for (int ch = 0; ch < kAdcChannelCount; ch++)
                            DropdownMenuItem(
                              value: ch,
                              child: Text(titles[ch]),
                            ),
                        ],
                        onChanged: (ch) {
                          if (ch != null) _pickCorner(corners, pos, ch);
                        },
                      ),
                    ),
                  ],
                ),
            ],
          ],
        );
      },
    );
  }
}
