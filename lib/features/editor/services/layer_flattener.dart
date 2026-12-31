import 'dart:typed_data';
import 'dart:ui';

import '../../../core/models/frame.dart';
import '../../../core/models/grid.dart';
import '../../../core/models/layer.dart';
import '../../../core/models/project.dart';
import '../../export/project_renderer.dart';
import '../../grid/grid_refit.dart';

/// Merging layers = rendering them exactly as they are composited today and
/// keeping the pixels instead of the recipe.
///
/// Reusing [ProjectRenderer] rather than writing a second compositor is the
/// whole point: a merge that dropped a blend mode, a shadow or a filter would
/// silently change the picture, and here it cannot - the bytes come out of the
/// same code path the export does.
abstract final class LayerFlattener {
  LayerFlattener._();

  /// Which layers a "Flatten" would fold together, in z-order.
  ///
  /// Grouped by [Layer.cellId], so a Photo Grid flattens **per cell** and keeps
  /// its partition: the alternative - baking the whole collage into one image -
  /// would silently stop it being a collage. Groups of one are skipped (there
  /// is nothing to merge), as are hidden layers, which a flatten must not
  /// resurrect.
  static List<List<Layer>> flattenGroups(Frame frame) {
    final groups = <String?, List<Layer>>{};
    for (final layer in frame.layers) {
      if (!layer.visible) continue;
      groups.putIfAbsent(layer.cellId, () => []).add(layer);
    }
    return [
      for (final group in groups.values)
        if (group.length > 1) group,
    ];
  }

  /// The layer directly beneath [id] that shares its cell - what "Merge down"
  /// folds it into - or null when there is nothing below it in that cell.
  static Layer? mergeDownTarget(Frame frame, String id) {
    final layers = frame.layers;
    final index = layers.indexWhere((l) => l.id == id);
    if (index <= 0) return null;
    final cell = layers[index].cellId;
    for (var i = index - 1; i >= 0; i--) {
      if (layers[i].cellId == cell && layers[i].visible) return layers[i];
    }
    return null;
  }

  /// The part of the canvas a merge of [layers] keeps: the cell they lie in, out
  /// to whole pixels, since nothing outside it shows. The whole canvas for free
  /// layers and for a cell without an area.
  ///
  /// A picture of the whole canvas would do for as long as the cell stays, but it
  /// is empty outside the photos, and the next layout would show that (#133).
  static Rect mergeArea(Project project, List<Layer> layers) {
    final canvas = Rect.fromLTWH(
      0,
      0,
      project.canvasWidth.toDouble(),
      project.canvasHeight.toDouble(),
    );
    final grid = project.grid;
    final cell = grid == null
        ? null
        : layoutGrid(grid, canvas.size).cells[layers.first.cellId];
    if (cell == null || cell.isEmpty) return canvas;
    return Rect.fromLTRB(
      cell.left.floorToDouble(),
      cell.top.floorToDouble(),
      cell.right.ceilToDouble(),
      cell.bottom.ceilToDouble(),
    ).intersect(canvas);
  }

  /// Renders [area] of the canvas (see [mergeArea]) with nothing but [layers] on
  /// it, in the given z-order, and returns the PNG bytes. The area begins and
  /// ends at whole pixels, so every pixel comes out as on the whole canvas.
  ///
  /// The grid is deliberately NOT applied: cell clipping is re-applied by the
  /// merged layer keeping its `cellId`, and baking the border in would double it
  /// on the next render.
  static Future<Uint8List> renderPng(List<Layer> layers, {required Rect area}) {
    return ProjectRenderer.renderPngSized(
      Frame(
        id: 'merge',
        layers: [
          for (final layer in layers)
            withTransform(
              layer,
              layer.transform.copyWith(
                position: layer.transform.position - area.topLeft,
              ),
            ),
        ],
      ),
      canvasWidth: area.width.round(),
      canvasHeight: area.height.round(),
    );
  }

  /// A name for the merged result: the bottom layer's, marked as merged.
  ///
  /// The two words are parameters because the result is a layer NAME the user
  /// sees in the Layers panel; UI callers pass the localized pair. English
  /// defaults keep this callable from a test with no localizations to hand.
  static String mergedName(
    List<Layer> layers, {
    String mergedLabel = 'Merged',
    String mergedSuffix = 'merged',
  }) => layers.isEmpty ? mergedLabel : '${layers.first.name} ($mergedSuffix)';

  /// Whether flattening [project]'s current frame would do anything.
  static bool canFlatten(Project project) =>
      flattenGroups(project.currentFrame).isNotEmpty;
}
