import 'block_reduction_cache.dart';
import 'histogram_cache.dart';
import 'tile_cache.dart';

/// The memoized stages of one envelope surface. Sharing one handle keeps their
/// generation/suppress-key upkeep driven by the same paint calls.
class GraphSurfaceCache {
  final TileGraphCache tiles = TileGraphCache();
  final BlockReductionCache reductions = BlockReductionCache();
  final ChannelHistogramCache histograms = ChannelHistogramCache();

  void clear() {
    tiles.clear();
    reductions.clear();
    histograms.clear();
  }

  void dispose() => clear();
}
