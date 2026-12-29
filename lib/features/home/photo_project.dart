import 'dart:math' as math;
import 'dart:ui' show Size;

import '../../core/models/grid.dart';
import '../../core/models/layer.dart';
import '../../core/models/layer_transform.dart';
import '../../core/models/project.dart';
import '../../core/rendering/canvas_geometry.dart';
import '../grid/grid_refit.dart';

/// New projects that start with imported photos.
///
/// Built without the editor's shared state on purpose. An import takes seconds,
/// and another project can be open when it ends: photos that were added through
/// the controller went into that one (#122). A project made here can be saved
/// whatever is open, and is loaded only if the editor is still free for it.

/// A photo in the app's assets, with its size, or null when that could not be
/// read.
typedef ImportedPhoto = ({String path, Size? pixels});

/// A project FROM a photo: the canvas takes the photo's pixel size and the
/// photo fills it. A photo of unknown size is centred on a default canvas.
Project projectFromPhoto(
  ImportedPhoto photo, {
  required String name,
  required String photoLabel,
}) {
  final pixels = photo.pixels;
  final w = pixels?.width.round() ?? Project.defaultCanvasWidth;
  final h = pixels?.height.round() ?? Project.defaultCanvasHeight;
  final project = _empty(name: name, width: w, height: h);
  return _withPhotos(project, [
    ImageLayer(
      id: _layerId(project, 0),
      name: photoLabel,
      assetPath: photo.path,
      transform: LayerTransform(
        position: project.canvasCenter,
        scale: pixels == null ? 1 : photoFitScale(pixels, w, h),
      ),
    ),
  ]);
}

/// A collage with one of [photos] in each cell of [grid], in order. It can have
/// fewer photos than cells, or none; photos beyond the last cell are left out.
Project collageFromPhotos(
  List<ImportedPhoto> photos, {
  required GridSpec grid,
  required int width,
  required int height,
  required String name,
  required String photoLabel,
}) {
  final project = _empty(
    name: name,
    width: width,
    height: height,
  ).copyWith(grid: grid);
  final cellIds = grid.cellIds;
  return _withPhotos(project, [
    for (var i = 0; i < math.min(photos.length, cellIds.length); i++)
      ImageLayer(
        id: _layerId(project, i),
        // "Photo", "Photo 2", ... as the editor numbers them.
        name: i == 0 ? photoLabel : '$photoLabel ${i + 1}',
        assetPath: photos[i].path,
        cellId: cellIds[i],
        transform: placeInCell(project, cellIds[i], photos[i].pixels)!,
      ),
  ]);
}

Project _empty({
  required String name,
  required int width,
  required int height,
}) {
  final now = DateTime.now();
  return Project.empty(
    id: 'pe_${now.microsecondsSinceEpoch}',
    name: name,
    width: width,
    height: height,
    createdAt: now,
  );
}

/// Like the frame id of [Project.empty]: the controller's own `l_<n>` never
/// meets it.
String _layerId(Project project, int index) => '${project.id}_l$index';

Project _withPhotos(Project project, List<ImageLayer> photos) =>
    project.copyWith(frames: [project.currentFrame.copyWith(layers: photos)]);
