import 'dart:io';

import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/rendering/canvas_geometry.dart';
import 'package:chromis/features/editor/layer_bounds.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/export/project_renderer.dart';
import 'package:chromis/features/grid/grid_templates.dart';
import 'package:chromis/features/home/photo_project.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// A collage's cells are shares of the canvas, so a new canvas moves them. What
/// lies in a cell has to go with it, or the border colour shows where a photo
/// should be; everything else moves as in an ordinary project (#130).

/// One way the editor changes the canvas of a [_side] x [_side] project, and
/// where it takes a layer that lies at [_place] in the right one of two columns:
/// to [at], [by] times as large.
typedef _Change = ({
  String name,
  void Function(EditorController) run,
  Offset at,
  double by,
});

const _side = 1080;
const _place = Offset(840, 500);

final _changes = <_Change>[
  (
    name: 'Canvas size',
    run: (c) => c.setCanvasSize(1920, 1080),
    at: const Offset(1493 + 1 / 3, 468 + 8 / 9),
    by: 16 / 9,
  ),
  (
    name: 'Canvas size with the layers scaled',
    run: (c) => c.setCanvasSize(1920, 1080, scaleContent: true),
    at: const Offset(1493 + 1 / 3, 468 + 8 / 9),
    by: 16 / 9,
  ),
  (
    name: 'a crop to a ratio',
    run: (c) => c.cropCanvas(608, 1080),
    at: const Offset(486, 500),
    by: 1,
  ),
  (
    name: 'a freeform crop',
    run: (c) => c.cropCanvasRect(const Rect.fromLTWH(540, 0, 540, 1080)),
    at: const Offset(435, 500),
    by: 1,
  ),
];

const _portrait = Size(3000, 4000);
const _landscape = Size(4000, 3000);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  setUp(() => container = ProviderContainer());
  tearDown(() => container.dispose());

  EditorController controller() =>
      container.read(editorControllerProvider.notifier);
  Project current() => container.read(editorControllerProvider).project;

  /// [start] opened in the editor and changed.
  Project changed(Project start, void Function(EditorController) change) {
    change(controller()..loadProject(start));
    return current();
  }

  final twoColumns = defaultGridTemplate(2).root;

  /// A new collage with a photo of [pixels] in every cell, as the app makes it.
  Project collage(
    GridNode root,
    Size pixels, {
    double border = GridSpec.defaultBorderWidth,
  }) => collageFromPhotos(
    List.filled(root.cellCount, (path: '/p.png', pixels: pixels)),
    grid: GridSpec(root: root, borderWidth: border, outerMargin: border),
    width: _side,
    height: _side,
    name: 'Collage',
    photoLabel: 'Photo',
  );

  /// [project] with [layers] in place of those of its only frame.
  Project holding(Project project, List<Layer> layers) =>
      project.copyWith(frames: [project.currentFrame.copyWith(layers: layers)]);

  for (final change in _changes) {
    group('after ${change.name}', () {
      test('every photo covers its cell, in every layout', () {
        final bare = <String>[];
        var collages = 0;
        for (var n = kMinGridPhotos; n <= kMaxGridPhotos; n++) {
          for (final template in gridTemplatesFor(n)) {
            for (final pixels in [_portrait, _landscape]) {
              final start = collage(template.root, pixels);
              expect(_bareCells(start, pixels), isEmpty);
              final end = changed(start, change.run);
              expect(end.grid, start.grid);
              final cells = _bareCells(end, pixels);
              if (cells.isNotEmpty) {
                bare.add('$n photos, ${template.label}, $pixels: $cells');
              }
              collages++;
            }
          }
        }
        expect(collages, 36);
        expect(bare, isEmpty, reason: '${bare.length} of 36 have a bare cell');
      });

      test('a panned and zoomed photo keeps its place in the cell', () {
        final start = collage(twoColumns, _landscape, border: 0);
        final placed = LayerTransform(
          position: _place,
          scale: 1.5 * photoCoverScale(_landscape, 540, 1080),
        );
        final photo = start.currentFrame.layers.last as ImageLayer;
        expect(photo.cellId, 'c1');
        final end = changed(
          holding(start, [
            start.currentFrame.layers.first,
            photo.copyWith(transform: placed),
          ]),
          change.run,
        );
        _expectPlaced(end.currentFrame.layers.last, change, placed);
      });

      test('a caption and a bubble in a cell go where a photo goes', () {
        const placed = LayerTransform(position: _place, scale: 2);
        final end = changed(
          holding(collage(twoColumns, _landscape, border: 0), const [
            TextLayer(
              id: 'text',
              name: 'Text',
              text: 'Text',
              fontFamily: 'Rubik',
              cellId: 'c1',
              transform: placed,
            ),
            BubbleLayer(
              id: 'bubble',
              name: 'Bubble',
              text: 'Bubble',
              cellId: 'c1',
              transform: placed,
            ),
          ]),
          change.run,
        );
        expect(end.currentFrame.layers, hasLength(2));
        for (final layer in end.currentFrame.layers) {
          _expectPlaced(layer, change, placed);
        }
      });

      test('a layer in no cell moves as in an ordinary project', () {
        final start = collage(twoColumns, _portrait);
        const free = <Layer>[
          TextLayer(
            id: 'free',
            name: 'Text',
            text: 'Text',
            fontFamily: 'Rubik',
            transform: LayerTransform(position: Offset(300, 200), scale: 2),
          ),
          // A cell this grid does not have.
          ImageLayer(
            id: 'lost',
            name: 'Photo',
            assetPath: '/p.png',
            cellId: 'c9',
            transform: LayerTransform(position: Offset(700, 900), scale: 0.5),
          ),
        ];
        final end = changed(
          holding(start, [...start.currentFrame.layers, ...free]),
          change.run,
        );
        final ordinary = changed(
          holding(start, free).copyWith(clearGrid: true),
          change.run,
        );
        expect(ordinary.grid, isNull);
        expect(end.currentFrame.layers.skip(2), ordinary.currentFrame.layers);
      });

      test('the photos of every frame and the hidden ones cover theirs', () {
        final made = collage(twoColumns, _portrait);
        final [left as ImageLayer, right as ImageLayer] =
            made.currentFrame.layers;
        final start = made.copyWith(
          frames: [
            made.currentFrame.copyWith(
              layers: [left, right.copyWith(visible: false)],
            ),
            made.currentFrame.copyWith(
              id: 'second',
              layers: [
                left.copyWith(id: 'second_left'),
                right.copyWith(id: 'second_right'),
              ],
            ),
          ],
        );
        final end = changed(start, change.run);
        expect(end.frames.map((f) => f.layers.length), [2, 2]);
        expect(_bareCells(end, _portrait), isEmpty);
      });

      test('one Undo gives the collage back', () {
        final start = collage(twoColumns, _portrait);
        expect(changed(start, change.run), isNot(start));
        controller().undo();
        expect(current(), start);
        expect(controller().canUndo, isFalse);
      });
    });
  }

  // Borders of 80 px leave no room for a cell on a canvas of 100. A photo
  // refitted into nothing would have the scale 0 for good.
  for (final scaled in [false, true]) {
    test('a photo outlives a canvas too small for its cell, '
        '${scaled ? 'scaled' : 'not scaled'}', () {
      final root = gridTemplatesFor(
        5,
      ).singleWhere((t) => t.label == 'Big left').root;
      final start = collage(root, _portrait, border: 80);
      final ordinary = start.copyWith(clearGrid: true);

      void shrink(EditorController c) =>
          c.setCanvasSize(100, 100, scaleContent: scaled);
      void shrinkAndGrow(EditorController c) {
        shrink(c);
        c.setCanvasSize(_side, _side, scaleContent: scaled);
      }

      final small = changed(start, shrink);
      expect(_cellsOf(small).values.every((cell) => cell.isEmpty), isTrue);
      expect(
        small.currentFrame.layers.map((l) => l.transform.scale),
        everyElement(greaterThan(0)),
      );
      // Such a cell counts as none, on the way there and on the way back.
      expect(small.frames, changed(ordinary, shrink).frames);
      expect(
        changed(start, shrinkAndGrow).frames,
        changed(ordinary, shrinkAndGrow).frames,
      );
    });
  }

  test('the export of a collage has no hole after Canvas size', () async {
    final dir = Directory.systemTemp.createTempSync('canvas_change');
    addTearDown(() => dir.deleteSync(recursive: true));
    const pixels = Size(540, 1080);
    ImportedPhoto photo(String name, img.Color color) {
      final image = img.Image(width: 540, height: 1080)..clear(color);
      final file = File('${dir.path}/$name.png')
        ..writeAsBytesSync(img.encodePng(image));
      return (path: file.path, pixels: pixels);
    }

    // The border colour is green and there is no border, so green is a hole.
    final start = collageFromPhotos(
      [
        photo('red', img.ColorRgb8(255, 0, 0)),
        photo('blue', img.ColorRgb8(0, 0, 255)),
      ],
      grid: GridSpec(
        root: twoColumns,
        borderColor: const Color(0xFF00FF00),
        borderWidth: 0,
        outerMargin: 0,
      ),
      width: _side,
      height: _side,
      name: 'Collage',
      photoLabel: 'Photo',
    );
    final end = changed(start, (c) => c.setCanvasSize(1920, 1080));
    final png = await ProjectRenderer.renderPngSized(
      end.currentFrame,
      canvasWidth: end.canvasWidth,
      canvasHeight: end.canvasHeight,
      grid: end.grid,
    );
    var red = 0, blue = 0, hole = 0;
    for (final pixel in img.decodePng(png)!) {
      if (pixel.r > 200) red++;
      if (pixel.b > 200) blue++;
      if (pixel.g > 200) hole++;
    }
    const half = 960 * 1080;
    expect(
      (red: red, blue: blue, hole: hole),
      (red: half, blue: half, hole: 0),
    );
  });
}

void _expectPlaced(Layer layer, _Change change, LayerTransform from) {
  final to = layer.transform;
  expect(to.position.dx, closeTo(change.at.dx, 1e-6), reason: layer.name);
  expect(to.position.dy, closeTo(change.at.dy, 1e-6), reason: layer.name);
  expect(to.scale, closeTo(from.scale * change.by, 1e-6), reason: layer.name);
}

Map<String, Rect> _cellsOf(Project project) => layoutGrid(
  project.grid!,
  Size(project.canvasWidth.toDouble(), project.canvasHeight.toDouble()),
).cells;

/// The cells of [project] that their photo of [pixels] does not cover.
List<String> _bareCells(Project project, Size pixels) {
  final cells = _cellsOf(project);
  bool covers(Layer photo, Rect cell) {
    final size = layerLogicalSize(photo, imagePixels: pixels);
    final shown = Rect.fromCenter(
      center: photo.transform.position,
      width: size.width,
      height: size.height,
    ).inflate(1e-6);
    return shown.left <= cell.left &&
        shown.top <= cell.top &&
        shown.right >= cell.right &&
        shown.bottom >= cell.bottom;
  }

  return [
    for (final (i, frame) in project.frames.indexed)
      for (final photo in frame.layers)
        if (!covers(photo, cells[photo.cellId]!)) 'frame $i ${photo.cellId}',
  ];
}
