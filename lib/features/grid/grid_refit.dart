import 'dart:math' as math;
import 'dart:ui';

import '../../core/models/grid.dart';
import '../../core/models/layer.dart';
import '../../core/models/layer_transform.dart';
import '../../core/models/project.dart';
import '../../core/rendering/canvas_geometry.dart';
import '../editor/layer_bounds.dart';

/// Moving a layer's content with its cell.
///
/// Every path that reshapes a Photo Grid - swapping template, changing the
/// photo count, dragging a divider, the border width - goes through
/// [applyGridSpec], so cell content follows its cell by one definition instead
/// of four. The cells are shares of the canvas, so a new canvas reshapes them
/// too: Canvas size and the crops go through [applyCanvasSize], Resize image
/// through `resizeProjectGeometry`, which also scales the borders. A new crop
/// changes the photo's shape and not the cell, and goes through [cropInCell].
///
/// A photo keeps its zoom, measured against the scale that just covers its
/// cell, and the point of it that lies in the middle of the cell. So a change
/// that is taken back leaves an untouched photo exactly as it was (#133). That
/// needs the photo's shape, which is why the functions here ask for the photos'
/// pixel sizes.
///
/// [coverCell] has the last word, here and in the editor's gestures: a photo
/// always covers its cell. Where the new cell has no room for the place a person
/// panned the photo to, the photo is moved, and stays there on the way back.
///
/// So the mapping is computed from the rects BEFORE and AFTER the change, never
/// step by step: a slider or a divider that goes too far and comes back would
/// lose the pan on the way. Callers holding a drag snapshot (PG-6) get that for
/// free by passing the project as it was when the drag started.

/// Where a photo goes in cell [cellId] of [project]: centred on the cell and
/// cover-scaled from [pixels] so it fills the cell edge to edge (the cell clip
/// hides the spill). Null when the project has no grid or no such cell. Without
/// [pixels] the scale is 1 - the caller could not read the photo's size, so
/// leave it as imported rather than guessing.
LayerTransform? placeInCell(Project project, String cellId, Size? pixels) {
  final grid = project.grid;
  if (grid == null) return null;
  final rect = layoutGrid(
    grid,
    Size(project.canvasWidth.toDouble(), project.canvasHeight.toDouble()),
  ).cells[cellId];
  if (rect == null) return null;
  return LayerTransform(
    position: rect.center,
    scale: pixels == null
        ? 1
        : photoCoverScale(pixels, rect.width, rect.height),
  );
}

/// The size of [layer] at scale 1, crop included, or null when it is no photo or
/// [photoPixels], the photos' pixel sizes by path, does not have its size. The
/// size of a file that could not be read is empty there, which is not one.
Size? photoUnit(Layer layer, Map<String, Size> photoPixels) {
  if (layer is! ImageLayer) return null;
  final pixels = photoPixels[layer.assetPath];
  if (pixels == null || pixels.isEmpty) return null;
  final unit = layerLogicalSize(layer, imagePixels: pixels, scale: 1);
  return unit.isEmpty ? null : unit;
}

/// The cell's bounding box in the photo's own frame.
Size _turned(Rect cell, double rotation) {
  final c = math.cos(rotation).abs();
  final s = math.sin(rotation).abs();
  return Size(
    cell.width * c + cell.height * s,
    cell.width * s + cell.height * c,
  );
}

/// The scale at which a photo of [unit] at scale 1 just covers [box].
double _cover(Size unit, Size box) =>
    math.max(box.width / unit.width, box.height / unit.height);

/// [t] zoomed in and moved as little as needed to cover [cell].
///
/// [unit] is the photo's size at scale 1. The photo's turn counts: all four
/// corners of the cell lie inside the turned photo.
LayerTransform coverCell(LayerTransform t, Size unit, Rect cell) {
  if (cell.isEmpty) return t;
  final box = _turned(cell, t.rotation);
  final scale = math.max(t.scale, _cover(unit, box));
  final c = math.cos(t.rotation);
  final s = math.sin(t.rotation);
  // The photo's centre from the cell's, along the photo's own axes, and how far
  // it may be off on each of them.
  final d = t.position - cell.center;
  final u = d.dx * c + d.dy * s;
  final v = d.dy * c - d.dx * s;
  final maxU = math.max(0.0, (unit.width * scale - box.width) / 2);
  final maxV = math.max(0.0, (unit.height * scale - box.height) / 2);
  final x = u.clamp(-maxU, maxU);
  final y = v.clamp(-maxV, maxV);
  return t.copyWith(
    scale: scale,
    position: x == u && y == v
        ? t.position
        : cell.center + Offset(x * c - y * s, x * s + y * c),
  );
}

/// [layer] with [crop] as its crop, and in a cell fitted again: it keeps its
/// zoom over "just covers the cell", and its offset from the middle of the cell
/// changes by the same factor.
///
/// The factor is there for the way back. [coverCell] alone would raise the zoom
/// where the new shape leaves the cell bare, and nothing would lower it when the
/// crop is taken back. With the factor that is the same place again, unless the
/// new shape had no room for the place a person panned the photo to.
///
/// Only the crop changes for a photo in no cell or in a cell without an area,
/// and for one whose size is not in [photoPixels].
ImageLayer cropInCell(
  Project project,
  ImageLayer layer,
  Rect crop, {
  required Map<String, Size> photoPixels,
}) {
  if (crop == layer.cropRect) return layer;
  final next = layer.copyWith(cropRect: crop);
  final grid = project.grid;
  final before = photoUnit(layer, photoPixels);
  final after = photoUnit(next, photoPixels);
  if (grid == null || before == null || after == null) return next;
  final cell = layoutGrid(
    grid,
    Size(project.canvasWidth.toDouble(), project.canvasHeight.toDouble()),
  ).cells[layer.cellId];
  if (cell == null || cell.isEmpty) return next;

  final t = layer.transform;
  final box = _turned(cell, t.rotation);
  final factor = _cover(after, box) / _cover(before, box);
  return next.copyWith(
    transform: coverCell(
      t.copyWith(
        position: cell.center + (t.position - cell.center) * factor,
        scale: t.scale * factor,
      ),
      after,
      cell,
    ),
  );
}

/// [transform] carried from cell rect [from] to cell rect [to].
///
/// With [unit], the size of a photo at scale 1, the photo keeps its zoom over
/// "just covers the cell" and the point of it in the middle of the cell, and
/// then has to cover [to] (see [coverCell]). There and back is the same place
/// again, unless [to] had no room for it.
///
/// Without [unit] - a caption, a bubble, a photo whose size is not known - the
/// scale changes by the larger of the two axis ratios. That keeps whatever
/// covered the cell covering it, but every step zooms in, the way back too.
///
/// A cell that does not change leaves the transform alone, and so does one
/// without an area: it has nothing to cover, and a scale of 0 could not be
/// undone by any later cell. A photo that comes out of such a cell only has to
/// cover the new one.
LayerTransform refitToCell(
  LayerTransform transform,
  Rect from,
  Rect to, {
  Size? unit,
}) {
  if (from == to || to.isEmpty) return transform;
  LayerTransform scaled(double factor) => transform.copyWith(
    position: to.center + (transform.position - from.center) * factor,
    scale: transform.scale * factor,
  );
  if (unit == null) {
    if (from.isEmpty) return transform;
    return scaled(math.max(to.width / from.width, to.height / from.height));
  }
  if (from.isEmpty) return coverCell(transform, unit, to);
  final r = transform.rotation;
  final factor = _cover(unit, _turned(to, r)) / _cover(unit, _turned(from, r));
  return coverCell(scaled(factor), unit, to);
}

/// [project] re-partitioned by [next]: every layer assigned to a cell follows
/// that cell from its old rect to its new one, a photo by its size in
/// [photoPixels] (see [refitToCell]).
///
/// Layers in a cell [next] no longer has (the photo count went down) are
/// removed - one undoable step together with the reshape, so an undo brings
/// them back. Free layers are untouched.
///
/// A new border width moves the cells as a new layout does, so the photos follow
/// it too. A new color or corner radius leaves every cell where it is, and with
/// it every layer.
Project applyGridSpec(
  Project project,
  GridSpec next, {
  required Map<String, Size> photoPixels,
}) {
  final current = project.grid;
  if (current == null) return project.copyWith(grid: next);

  final canvas = Size(
    project.canvasWidth.toDouble(),
    project.canvasHeight.toDouble(),
  );
  final before = layoutGrid(current, canvas).cells;
  final after = layoutGrid(next, canvas).cells;

  return project.copyWith(
    grid: next,
    frames: [
      for (final frame in project.frames)
        frame.copyWith(
          layers: [
            for (final layer in frame.layers)
              ?_refit(layer, before, after, photoPixels),
          ],
        ),
    ],
  );
}

/// [project] on a canvas of [width] x [height], its grid as it is: every layer
/// in a cell follows that cell from its old rect to its new one, a photo by its
/// size in [photoPixels] (see [refitToCell]), and [free] says where any other
/// layer goes.
///
/// A layer is in a cell when its `cellId` names a cell of this grid, whatever
/// kind of layer it is, hidden or not, in every frame. A `cellId` the grid does
/// not have counts as free, as it does for both painters. So does a cell without
/// an area: borders wider than a small canvas has room for leave some. On the
/// canvas that gives such a cell its area back the layer is free once more, so
/// that the old size brings the old place back, and then a photo has to cover
/// the cell, which it may not at any other size.
Project applyCanvasSize(
  Project project,
  int width,
  int height, {
  required Map<String, Size> photoPixels,
  required LayerTransform Function(LayerTransform) free,
}) {
  final grid = project.grid;
  Map<String, Rect> cellsOn(int w, int h) => grid == null
      ? const {}
      : layoutGrid(grid, Size(w.toDouble(), h.toDouble())).cells;
  final before = cellsOn(project.canvasWidth, project.canvasHeight);
  final after = cellsOn(width, height);

  LayerTransform moved(Layer layer) {
    final from = before[layer.cellId];
    final to = after[layer.cellId];
    if (from == null || to == null || to.isEmpty) return free(layer.transform);
    return refitToCell(
      from.isEmpty ? free(layer.transform) : layer.transform,
      from,
      to,
      unit: photoUnit(layer, photoPixels),
    );
  }

  return project.copyWith(
    canvasWidth: width,
    canvasHeight: height,
    frames: [
      for (final frame in project.frames)
        frame.copyWith(
          layers: [
            for (final layer in frame.layers)
              withTransform(layer, moved(layer)),
          ],
        ),
    ],
  );
}

/// [project] with each cell's photos rotated one cell forward (c0 -> c1 -> ...
/// -> c0), re-fitted into their new cells by their sizes in [photoPixels].
/// Deterministic on purpose: a random shuffle would be untestable and could
/// return the same arrangement.
Project shuffleGridCells(
  Project project, {
  required Map<String, Size> photoPixels,
}) {
  final grid = project.grid;
  if (grid == null || grid.cellCount < 2) return project;
  final ids = grid.cellIds;
  final rects = layoutGrid(
    grid,
    Size(project.canvasWidth.toDouble(), project.canvasHeight.toDouble()),
  ).cells;

  String? nextCell(String? id) {
    final i = ids.indexOf(id ?? '');
    return i < 0 ? null : ids[(i + 1) % ids.length];
  }

  return project.copyWith(
    frames: [
      for (final frame in project.frames)
        frame.copyWith(
          layers: [
            for (final layer in frame.layers)
              if (nextCell(layer.cellId) case final target?)
                _withCell(
                  layer,
                  target,
                  refitToCell(
                    layer.transform,
                    rects[layer.cellId]!,
                    rects[target]!,
                    unit: photoUnit(layer, photoPixels),
                  ),
                )
              else
                layer,
          ],
        ),
    ],
  );
}

/// [layer] carried to its cell's new rect, or null when that cell is gone.
Layer? _refit(
  Layer layer,
  Map<String, Rect> before,
  Map<String, Rect> after,
  Map<String, Size> photoPixels,
) {
  final from = before[layer.cellId];
  final to = after[layer.cellId];
  // In no cell, or in one this grid never had, which is free as well - see
  // [applyCanvasSize]. Asked first: a new border must not take it away.
  if (from == null) return layer;
  if (to == null) return null; // the cell no longer exists - drop the content
  return withTransform(
    layer,
    refitToCell(layer.transform, from, to, unit: photoUnit(layer, photoPixels)),
  );
}

/// [layer] with [transform] in place of its own, whatever kind of layer it is.
Layer withTransform(Layer layer, LayerTransform transform) => switch (layer) {
  ImageLayer() => layer.copyWith(transform: transform),
  TextLayer() => layer.copyWith(transform: transform),
  BubbleLayer() => layer.copyWith(transform: transform),
};

/// [layer] reassigned to [cellId] with [transform]. Shared with the controller
/// so cell reassignment has one definition.
Layer assignCell(Layer layer, String cellId, LayerTransform transform) =>
    _withCell(layer, cellId, transform);

Layer _withCell(Layer layer, String cellId, LayerTransform transform) =>
    switch (layer) {
      ImageLayer() => layer.copyWith(cellId: cellId, transform: transform),
      TextLayer() => layer.copyWith(cellId: cellId, transform: transform),
      BubbleLayer() => layer.copyWith(cellId: cellId, transform: transform),
    };
