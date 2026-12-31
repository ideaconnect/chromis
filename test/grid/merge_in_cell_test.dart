import 'dart:io';
import 'dart:math' as math;

import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/features/editor/layer_bounds.dart';
import 'package:chromis/features/editor/services/layer_flattener.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/export/project_renderer.dart';
import 'package:chromis/features/grid/grid_templates.dart';
import 'package:chromis/features/home/photo_project.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// Layers merged inside a collage cell become a picture of that cell, and not of
/// the whole canvas: empty outside the photos, such a picture left a strip of
/// the next cell bare (#133).
///
/// Real files and real pixels. The border is green and the photos have no green
/// in them, so green inside a cell is a hole.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pixels = Size(600, 800);
  late Directory dir;
  late String below;
  late String above;

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('chromis_merge_in_cell');
    // Close in color on purpose. The export's filter runs over a merged picture
    // once more, which softens a hard edge between two photos by about a tenth
    // of its height. That is as old as the merge and not what is tested here.
    String photo(String name, (int, int) Function(int x, int y) redAndBlue) {
      final image = img.Image(width: 600, height: 800);
      for (final p in image) {
        final (red, blue) = redAndBlue(p.x, p.y);
        p.setRgb(red, 0, blue);
      }
      final file = File('${dir.path}/$name.png')
        ..writeAsBytesSync(img.encodePng(image));
      return file.path;
    }

    below = photo('below', (x, y) => (85 + x ~/ 40, 85 + y ~/ 54));
    above = photo('above', (_, _) => (100, 100));
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  GridNode layout(String label) =>
      gridTemplatesFor(2).singleWhere((t) => t.label == label).root;

  Future<img.Image> export(Project project) async => img.decodePng(
    await ProjectRenderer.renderPngSized(
      project.currentFrame,
      canvasWidth: project.canvasWidth,
      canvasHeight: project.canvasHeight,
      grid: project.grid,
    ),
  )!;

  Rect cellOf(Project project, String id) =>
      layoutGrid(project.grid!, const Size(1080, 1080)).cells[id]!;

  for (final (label, cell, area) in const [
    ('Side by side', 'c0', Rect.fromLTWH(12, 12, 522, 1056)),
    // This cell begins at 672.72, inside a pixel.
    ('Wide left', 'c1', Rect.fromLTWH(672, 12, 396, 1056)),
  ]) {
    test('a merge in $cell of "$label" is a picture of the cell', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final controller = container.read(editorControllerProvider.notifier);
      Project current() => container.read(editorControllerProvider).project;

      // A photo that covers the cell and one above it at half that scale, off
      // the middle. The other cell has a photo of its own.
      final made = collageFromPhotos(
        List.filled(2, (path: below, pixels: pixels)),
        grid: GridSpec(
          root: layout(label),
          borderColor: const Color(0xFF00FF00),
        ),
        width: 1080,
        height: 1080,
        name: 'Collage',
        photoLabel: 'Photo',
      );
      final covering = made.currentFrame.layers.singleWhere(
        (l) => l.cellId == cell,
      );
      final small = ImageLayer(
        id: 'small',
        name: 'Small',
        assetPath: above,
        cellId: cell,
        transform: LayerTransform(
          position: covering.transform.position + const Offset(-61, 140),
          scale: covering.transform.scale / 2,
        ),
      );
      controller.loadProject(
        made.copyWith(
          frames: [
            made.currentFrame.copyWith(
              layers: [...made.currentFrame.layers, small],
            ),
          ],
        ),
      );
      controller.photoPixels.addAll({below: pixels, above: pixels});
      final before = await export(current());

      final group = LayerFlattener.flattenGroups(current().currentFrame).single;
      expect(group.map((l) => l.id), [covering.id, 'small']);
      final asked = LayerFlattener.mergeArea(current(), group);
      expect(asked, area);
      final png = await LayerFlattener.renderPng(group, area: asked);
      final picture = img.decodePng(png)!;
      expect((picture.width, picture.height), (area.width, area.height));
      final file = File('${dir.path}/merged_$cell.png')..writeAsBytesSync(png);
      controller.applyMerges([
        MergedLayerSpec(
          ids: [for (final layer in group) layer.id],
          assetPath: file.path,
          name: 'Merged',
          area: asked,
        ),
      ]);

      final merged = controller.imageLayer(
        container.read(editorControllerProvider).selectedLayerId!,
      )!;
      expect(merged.assetPath, file.path);
      expect(merged.cellId, cell);
      expect(merged.transform.position, area.center);
      expect(merged.transform.scale, closeTo(2.4, 1e-9));
      expect(merged.cropRect, const Rect.fromLTWH(0, 0, 1, 1));
      final size = layerLogicalSize(
        merged,
        imagePixels: Size(picture.width + 0.0, picture.height + 0.0),
      );
      final shown = Rect.fromCenter(
        center: merged.transform.position,
        width: size.width,
        height: size.height,
      ).inflate(1e-6);
      final home = cellOf(current(), cell);
      expect(shown.expandToInclude(home), shown, reason: 'it covers the cell');
      expect(
        _farthest(await export(current()), before, except: home),
        lessThanOrEqualTo(2),
      );

      // As the canvas does once it has read the new file.
      controller.photoPixels[file.path] = area.size;
      controller.setGridTemplate(layout('Stacked'));
      final after = await export(current());
      expect(_green(after, cellOf(current(), 'c0')), 0);
      expect(_green(after, cellOf(current(), 'c1')), 0);
      // The border is there, or no green would say nothing.
      expect(_green(after, const Rect.fromLTWH(0, 0, 1080, 12)), 1080 * 12);
    });
  }
}

/// The largest difference of one channel between [a] and [b], without the
/// pixels that the edge of [except] runs through. Two layers cover such a pixel
/// twice in part, the picture of both does so once.
num _farthest(img.Image a, img.Image b, {required Rect except}) {
  expect((a.width, a.height), (b.width, b.height));
  bool cut(int pixel, double edge) => pixel < edge && edge < pixel + 1;
  num far = 0;
  for (final p in a) {
    if (cut(p.x, except.left) ||
        cut(p.x, except.right) ||
        cut(p.y, except.top) ||
        cut(p.y, except.bottom)) {
      continue;
    }
    final q = b.getPixel(p.x, p.y);
    far = [
      far,
      (p.r - q.r).abs(),
      (p.g - q.g).abs(),
      (p.b - q.b).abs(),
      (p.a - q.a).abs(),
    ].reduce(math.max);
  }
  return far;
}

/// How many pixels that lie wholly in [rect] show some of the border's color.
int _green(img.Image image, Rect rect) {
  var count = 0;
  for (var y = rect.top.ceil(); y < rect.bottom.floor(); y++) {
    for (var x = rect.left.ceil(); x < rect.right.floor(); x++) {
      if (image.getPixel(x, y).g > 8) count++;
    }
  }
  return count;
}
