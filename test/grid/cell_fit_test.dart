import 'dart:io';
import 'dart:math' as math;

import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/rendering/canvas_geometry.dart';
import 'package:chromis/features/editor/layer_bounds.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/editor/widgets/editor_canvas.dart';
import 'package:chromis/features/editor/widgets/project_canvas.dart';
import 'package:chromis/features/grid/grid_templates.dart';
import 'package:chromis/features/home/photo_project.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// A photo in a collage keeps its zoom and its part of the picture through every
/// change of the cells, and always covers its cell (#133). A new crop changes
/// the photo's shape and not the cell: the photo keeps its zoom and covers then
/// too (#136).
///
/// Each step used to zoom in, because it did not know the photo's shape: two
/// taps, there and back, left a photo at 4 times its zoom. So these tests are
/// about the way back as much as about the step, over all layouts and over
/// photos of four shapes, and they go through the real controller. The canvas
/// reads the shapes from the files, so the last group shows a real one.

const _side = 1080;

/// The photos, a path for each shape.
const _pixels = {
  '/3x4.png': Size(300, 400),
  '/4x3.png': Size(400, 300),
  '/1x1.png': Size(300, 300),
  '/16x9.png': Size(480, 270),
};
const _portrait = '/3x4.png';
const _landscape = '/4x3.png';

const _full = Rect.fromLTRB(0, 0, 1, 1);
const _leftHalf = Rect.fromLTRB(0, 0, 0.5, 1);
const _rightHalf = Rect.fromLTRB(0.5, 0, 1, 1);

GridNode _layout(int count, String label) =>
    gridTemplatesFor(count).singleWhere((t) => t.label == label).root;

final _sideBySide = _layout(2, 'Side by side');
final _stacked = _layout(2, 'Stacked');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  setUp(() => container = ProviderContainer());
  tearDown(() => container.dispose());

  EditorController controller() =>
      container.read(editorControllerProvider.notifier);
  Project current() => container.read(editorControllerProvider).project;

  /// [start] opened in the editor, once the canvas has read its photos.
  EditorController open(Project start) => controller()
    ..loadProject(start)
    ..photoPixels.addAll(_pixels);

  group('another layout', () {
    test('keeps every photo at its cover, and back is where it was', () {
      final wrong = <String>[];
      var ways = 0;
      for (final way in _ways()) {
        ways++;
        final c = open(way.start)..setGridTemplate(way.to);
        wrong.addAll(_bare(current()).map((e) => '${way.name}: $e'));
        for (final (photo, cell) in _photosIn(current())) {
          final cover = photoCoverScale(
            _pixels[photo.assetPath]!,
            cell.width,
            cell.height,
          );
          if (!_near(photo.transform.scale, cover)) {
            wrong.add('${way.name}: ${photo.cellId} is zoomed in');
          }
        }
        c.setGridTemplate(way.start.grid!.root);
        wrong.addAll(_notBack(current(), way.start).map((e) => way.name + e));
      }
      expect(ways, 256);
      expect(wrong, isEmpty);
    });

    test('knows the shape of a cropped photo', () {
      final wrong = <String>[];
      for (final way in _ways(
        place: (photo, cell) => photo.copyWith(
          cropRect: const Rect.fromLTWH(0, 0, 0.5, 1),
          transform: LayerTransform(
            position: cell.center,
            scale: _halfCover(photo, cell),
          ),
        ),
      )) {
        final c = open(way.start)..setGridTemplate(way.to);
        wrong.addAll(_bare(current()).map((e) => '${way.name}: $e'));
        for (final (photo, cell) in _photosIn(current())) {
          if (!_near(photo.transform.scale, _halfCover(photo, cell))) {
            wrong.add('${way.name}: ${photo.cellId} is zoomed in');
          }
        }
        c.setGridTemplate(way.start.grid!.root);
        wrong.addAll(_notBack(current(), way.start).map((e) => way.name + e));
      }
      expect(wrong, isEmpty);
    });

    for (final degrees in [10, 90]) {
      test('knows a photo turned by $degrees degrees', () {
        final wrong = <String>[];
        for (final way in _ways(place: _turnedBy(degrees))) {
          expect(_bare(way.start), isEmpty);
          final c = open(way.start)..setGridTemplate(way.to);
          wrong.addAll(_bare(current()).map((e) => '${way.name}: $e'));
          c.setGridTemplate(way.start.grid!.root);
          wrong.addAll(_notBack(current(), way.start).map((e) => way.name + e));
        }
        expect(wrong, isEmpty);
      });
    }

    // The right one of two columns becomes the lower one of two rows. The point
    // of the photo in the middle of the cell stays there if the cell has room.
    for (final (name, at, there, back) in const [
      (
        'keeps a panned and zoomed photo in place',
        Offset(1010, 440),
        Offset(690, 735),
        Offset(1010, 440),
      ),
      (
        'moves a photo whose place has no room, and it stays moved',
        Offset(1410, 440),
        Offset(810, 735),
        Offset(1170, 440),
      ),
    ]) {
      test(name, () {
        final c = open(_twoColumnsWith(at))..setGridTemplate(_stacked);
        _expectPlaced(_right(current()), there, 81 / 22);
        expect(_bare(current()), isEmpty);
        c.setGridTemplate(_sideBySide);
        _expectPlaced(_right(current()), back, 54 / 11);
        expect(_bare(current()), isEmpty);
      });
    }

    test('covers with a photo that left a strip bare', () {
      final start = _collage(_sideBySide, _portrait, place: _atNineTenths);
      expect(_bare(start), hasLength(2));
      final c = open(start)..setGridBorder(color: const Color(0xFF112233));
      expect(current().grid!.borderColor, const Color(0xFF112233));
      expect(current().frames, start.frames, reason: 'no cell has changed');
      c.setGridTemplate(_stacked);
      expect(_bare(current()), isEmpty);
    });
  });

  test('Shuffle all the way round is where it began', () {
    final wrong = <String>[];
    for (final (name, start) in _collages()) {
      final c = open(start);
      for (var tap = 1; tap <= start.grid!.cellCount; tap++) {
        c.shuffleGridPhotos();
        wrong.addAll(_bare(current()).map((e) => '$name, tap $tap: $e'));
      }
      wrong.addAll(_notBack(current(), start).map((e) => name + e));
    }
    expect(wrong, isEmpty);
  });

  test('two divider drags, there and back', () {
    void drag(List<double> ticks) {
      final divider = layoutGrid(
        current().grid!,
        const Size.square(_side + 0.0),
      ).dividers.single;
      controller().beginDividerDrag();
      for (final px in ticks) {
        controller().dragDivider(divider, px);
      }
      controller().endDividerDrag();
    }

    for (final path in _pixels.keys) {
      final start = _collage(_sideBySide, path);
      open(start);
      drag([80, 200]);
      expect(_cellsOf(current())['c0']!.width, closeTo(722, 1e-6));
      expect(_bare(current()), isEmpty, reason: path);
      drag([-90, -200]);
      expect(_bare(current()), isEmpty, reason: path);
      expect(_notBack(current(), start), isEmpty, reason: path);
    }
  });

  test('more photos and two again', () {
    for (final path in _pixels.keys) {
      for (final count in [3, 4, 5]) {
        final start = _collage(_sideBySide, path);
        final c = open(start)..setGridPhotoCount(count);
        expect(_bare(current()), isEmpty, reason: '$path, $count photos');
        c.setGridPhotoCount(2);
        expect(
          _notBack(current(), start),
          isEmpty,
          reason: '$path, $count photos',
        );
      }
    }
  });

  test('a photo dragged to the last cell and back', () {
    final wrong = <String>[];
    for (final (name, start) in _collages()) {
      final photo = start.currentFrame.layers.first.id;
      final c = open(start)..moveLayerToCell(photo, start.grid!.cellIds.last);
      wrong.addAll(_bare(current()).map((e) => '$name: $e'));
      c.moveLayerToCell(photo, 'c0');
      wrong.addAll(_notBack(current(), start).map((e) => name + e));
    }
    expect(wrong, isEmpty);
  });

  group('another canvas', () {
    for (final (name, change) in <(String, void Function(EditorController))>[
      ('Canvas size 1920 x 1080', (c) => c.setCanvasSize(1920, 1080)),
      ('Canvas size 2160 x 2160', (c) => c.setCanvasSize(2160, 2160)),
      ('a crop to 608 x 1080', (c) => c.cropCanvas(608, 1080)),
    ]) {
      test('$name, and back', () {
        final wrong = <String>[];
        for (final (name, start) in _collages()) {
          final c = open(start);
          change(c);
          wrong.addAll(_bare(current()).map((e) => '$name: $e'));
          c.setCanvasSize(_side, _side);
          wrong.addAll(_notBack(current(), start).map((e) => name + e));
        }
        expect(wrong, isEmpty);
      });
    }

    test('keeps a panned and zoomed photo in place', () {
      open(_twoColumnsWith(const Offset(840, 500))).setCanvasSize(1920, 1080);
      _expectPlaced(_right(current()), const Offset(1470, 500), 54 / 11);
    });

    // At 300 the four cells on the right are lower than their borders. A photo
    // in one keeps its place, which is right for the old canvas and no other.
    test('covers a cell again that had no area in between', () {
      final c = open(_collage(_layout(5, 'Big left'), _portrait, border: 80));
      c.setCanvasSize(300, 300);
      expect(
        [
          for (final MapEntry(key: id, value: cell) in _cellsOf(
            current(),
          ).entries)
            if (cell.isEmpty) id,
        ],
        ['c1', 'c2', 'c3', 'c4'],
      );
      c.setCanvasSize(600, 600);
      expect(_bare(current()), isEmpty, reason: 'at 600');
      c.setCanvasSize(_side, _side);
      expect(_bare(current()), isEmpty, reason: 'at $_side');
    });
  });

  group('the border', () {
    test('at 0 leaves no frame', () {
      final wrong = <String>[];
      for (final (name, start) in _collages()) {
        open(start).setGridBorder(width: 0);
        wrong.addAll(_bare(current()).map((e) => '$name: $e'));
      }
      expect(wrong, isEmpty);
    });

    test('too wide and back in one drag is one step that moves nothing', () {
      final wrong = <String>[];
      for (final (name, start) in _collages(
        // Panned as far as it goes: the wider border has no room for that.
        place: (photo, cell) {
          final size = layerLogicalSize(
            photo,
            imagePixels: _pixels[photo.assetPath],
          );
          return photo.copyWith(
            transform: photo.transform.copyWith(
              position:
                  cell.center +
                  Offset(size.width - cell.width, size.height - cell.height) /
                      2,
            ),
          );
        },
      )) {
        final c = open(start);
        for (var width = 13; width <= 80; width++) {
          c.setGridBorder(width: width + 0.0);
        }
        wrong.addAll(_bare(current()).map((e) => '$name, at 80: $e'));
        for (var width = 79; width >= 12; width--) {
          c.setGridBorder(width: width + 0.0);
        }
        c.endEdit();
        wrong.addAll(_notBack(current(), start).map((e) => name + e));
        c.undo();
        expect(current(), start);
        expect(c.canUndo, isFalse);
      }
      expect(wrong, isEmpty);
    });

    // Borders of 80 px leave no room for a cell on a canvas of 120. A photo
    // refitted into nothing would have the scale 0 for good.
    test('that leaves no cell does not lose the photos', () {
      final c = open(_collage(_layout(4, '2 x 2'), _portrait, side: 120))
        ..setGridBorder(width: 80);
      expect(_cellsOf(current()).values.every((cell) => cell.isEmpty), isTrue);
      expect(
        current().currentFrame.layers.map((l) => l.transform.scale),
        everyElement(greaterThan(0)),
      );
      c
        ..endEdit()
        ..setGridTemplate(_layout(4, 'Rows'))
        ..setGridBorder(width: 12);
      expect(_bare(current()), isEmpty);
    });
  });

  group('a new crop', () {
    void cropAll(Project start, Rect crop) {
      for (final layer in start.currentFrame.layers) {
        controller().setImageCrop(layer.id, crop);
      }
    }

    for (final degrees in [0, 10, 90]) {
      test('covers, and taken back is where it was, at $degrees degrees', () {
        final wrong = <String>[];
        var ways = 0;
        for (final (name, start) in _collages(place: _turnedBy(degrees))) {
          for (final crop in const [
            _leftHalf,
            _rightHalf,
            Rect.fromLTRB(0, 0, 1, 0.5), // the top half
            Rect.fromLTRB(0, 0.1, 1, 1), // a tenth off the top
            Rect.fromLTRB(0, 0, 0.9, 1), // a tenth off the right
          ]) {
            ways++;
            open(start);
            cropAll(start, crop);
            wrong.addAll(_bare(current()).map((e) => '$name, $crop: $e'));
            for (final (photo, cell) in _photosIn(current())) {
              if (!_near(photo.transform.scale, _justCovers(photo, cell))) {
                wrong.add('$name, $crop: ${photo.cellId} is zoomed in');
              }
              if ((photo.transform.position - cell.center).distance > 1e-6) {
                wrong.add('$name, $crop: ${photo.cellId} is off the middle');
              }
            }
            cropAll(start, _full);
            wrong.addAll(
              _notBack(current(), start).map((e) => '$name, $crop$e'),
            );
          }
        }
        expect(ways, 360);
        expect(wrong, isEmpty);
      });
    }

    // Only the right photo is cropped, to its left half. Its offset from the
    // middle of the cell shrinks with its zoom, and then it has to cover.
    for (final (name, at, there, back) in const [
      (
        'keeps a panned and zoomed photo in place',
        Offset(1010, 440),
        Offset(960, 465),
        Offset(1010, 440),
      ),
      (
        'moves a photo whose place has no room, and it stays moved',
        Offset(1410, 440),
        Offset(1080, 465),
        Offset(1170, 440),
      ),
    ]) {
      test(name, () {
        final c = open(_twoColumnsWith(at));
        final id = _right(current()).id;
        c.setImageCrop(id, _leftHalf);
        _expectPlaced(_right(current()), there, 81 / 22);
        expect(_bare(current()), isEmpty);
        c.setImageCrop(id, _full);
        _expectPlaced(_right(current()), back, 54 / 11);
        expect(_bare(current()), isEmpty);
      });
    }

    /// Crops the first photo of [start] and expects nothing but its crop to
    /// change. [read] is what else the canvas has read.
    void expectOnlyCropped(Project start, [Map<String, Size> read = const {}]) {
      final before = start.currentFrame.layers.first as ImageLayer;
      open(start)
        ..photoPixels.addAll(read)
        ..setImageCrop(before.id, _leftHalf);
      final after = current().currentFrame.layers.first as ImageLayer;
      expect(after.cropRect, _leftHalf);
      expect(after.transform, before.transform);
    }

    test('only crops a photo in no cell', () {
      expectOnlyCropped(
        _collage(
          _sideBySide,
          _portrait,
          place: (photo, _) => photo.copyWith(clearCell: true),
        ),
      );
    });

    test('only crops a photo whose size is not known', () {
      final start = _collage(_sideBySide, '/unknown.png');
      expectOnlyCropped(start);
      // What a file that could not be read has.
      expectOnlyCropped(start, {'/unknown.png': Size.zero});
    });

    test('only crops in a cell without an area', () {
      final start = _collage(
        _layout(4, '2 x 2'),
        _portrait,
        side: 120,
        border: 80,
      );
      expect(_cellsOf(start).values.every((cell) => cell.isEmpty), isTrue);
      expectOnlyCropped(start);
    });

    test('is one undo step each time', () {
      final start = _collage(_sideBySide, _portrait);
      final id = start.currentFrame.layers.first.id;
      final c = open(start)..setImageCrop(id, _leftHalf);
      final cropped = current();
      c
        ..setImageCrop(id, _full)
        ..undo();
      expect(current(), cropped);
      c.undo();
      expect(current(), start);
      expect(c.canUndo, isFalse);
    });

    test('that the photo has already changes nothing', () {
      final start = _collage(_sideBySide, _portrait, place: _atNineTenths);
      final c = open(start)
        ..setImageCrop(start.currentFrame.layers.first.id, _full);
      expect(current(), start);
      expect(c.canUndo, isFalse);
    });

    test('covers with a photo that left a strip bare', () {
      final start = _collage(_sideBySide, _portrait, place: _atNineTenths);
      expect(_bare(start), hasLength(2));
      open(start);
      cropAll(start, _leftHalf);
      expect(_bare(current()), isEmpty);
    });

    // Such a project has the new crop, and the old scale and place.
    test('repairs a photo that an older version cropped', () {
      final start = _collage(
        _sideBySide,
        _portrait,
        place: (photo, _) => photo.copyWith(cropRect: _leftHalf),
      );
      expect(_bare(start), hasLength(2));

      open(start);
      cropAll(start, _full);
      expect(
        _notBack(current(), _collage(_sideBySide, _portrait)),
        isEmpty,
        reason: 'Reset crop gives the photo as it was placed',
      );

      open(start);
      cropAll(start, _rightHalf);
      expect(_bare(current()), isEmpty, reason: 'another crop covers');
    });
  });

  group('on the real canvas', () {
    late Directory tmp;
    late File file;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('chromis_cell_fit');
      file = File('${tmp.path}/photo.png')
        ..writeAsBytesSync(img.encodePng(img.Image(width: 300, height: 400)));
      // The composition's own decode has no part in this; the canvas reads the
      // header of the file by itself.
      ProjectCanvas.fileExists = (_) => false;
      ProjectCanvas.existsCache.clear();
    });
    tearDown(() {
      ProjectCanvas.fileExists = ProjectCanvas.defaultFileExists;
      ProjectCanvas.existsCache.clear();
      tmp.deleteSync(recursive: true);
    });

    // The canvas is 1080 wide and shown at 400.
    const shown = 400.0;
    const scale = shown / _side;
    const pixels = Size(300, 400);

    /// Two portrait photos side by side.
    Project board() => _collage(_sideBySide, file.path, pixels: pixels);

    Future<void> mount(WidgetTester tester) => tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: SizedBox.square(
                dimension: shown,
                child: EditorCanvas(
                  onEmptyTap: () {},
                  dropPlaceholder: const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Future<void> until(
      WidgetTester tester,
      bool Function() done,
      String what,
    ) async {
      for (var round = 0; round < 500 && !done(); round++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(done(), isTrue, reason: '$what never came');
    }

    /// [board], once the canvas has read the photos' shape. The frame around the
    /// selected photo shows that: until then it is square.
    Future<Project> show(WidgetTester tester) async {
      final start = board();
      controller()
        ..loadProject(start)
        ..selectLayer(start.currentFrame.layers.first.id);
      await mount(tester);
      final frame = find.byWidgetPredicate(
        (w) =>
            w is CustomPaint &&
            '${w.painter.runtimeType}' == '_SelectionPainter',
      );
      bool measured() {
        // The frame stands 10 px off the photo on every side.
        final size = tester.getSize(frame) - const Offset(20, 20) as Size;
        return (size.width / size.height - 3 / 4).abs() < 1e-3;
      }

      await until(tester, measured, 'the size of the photos');
      return start;
    }

    testWidgets('another layout and back, by the shape in the file', (
      tester,
    ) async {
      final start = await show(tester);
      final sizes = {file.path: pixels};

      controller().setGridTemplate(_stacked);
      await tester.pump();
      expect(_bare(current(), sizes), isEmpty);
      for (final layer in current().currentFrame.layers) {
        expect(layer.transform.scale, closeTo(3.2, 1e-9));
      }

      controller().setGridTemplate(_sideBySide);
      await tester.pump();
      expect(_notBack(current(), start), isEmpty);
    });

    testWidgets('a photo that could not be read is tried on the next open', (
      tester,
    ) async {
      final bytes = file.readAsBytesSync();
      file.deleteSync();
      Size? known() => controller().photoPixels[file.path];
      controller().loadProject(board());
      await mount(tester);
      await until(tester, () => known() != null, 'the answer');
      expect(known(), Size.zero);

      file.writeAsBytesSync(bytes);
      controller().loadProject(board());
      await tester.pump();
      await until(tester, () => known() == pixels, 'the size');
    });

    testWidgets('two fingers turn a photo, and it still covers', (
      tester,
    ) async {
      await show(tester);
      final centre =
          tester.getTopLeft(find.byType(EditorCanvas)) +
          _cellsOf(current())['c0']!.center * scale;
      // One below the other, turned by [degrees].
      Offset finger(double degrees) =>
          Offset.fromDirection((90 + degrees) * math.pi / 180, 70);

      // A turn alone is no gesture yet, a spread is. From there on the fingers
      // keep their distance, so nothing but the turn asks for a zoom.
      final one = await tester.startGesture(centre - finger(0));
      final other = await tester.startGesture(centre + finger(0) / 7);
      await other.moveTo(centre + finger(0));
      await tester.pump();
      for (var degrees = 1.0; degrees <= 20; degrees++) {
        await one.moveTo(centre - finger(degrees));
        await other.moveTo(centre + finger(degrees));
        await tester.pump();
      }
      await one.up();
      await other.up();
      await tester.pump();

      final photo = current().currentFrame.layers.first;
      expect(photo.transform.rotation, closeTo(20 * math.pi / 180, 1e-3));
      expect(_bare(current(), {file.path: pixels}), isEmpty);
      // From 2.4, and no more than the corners need.
      expect(photo.transform.scale, closeTo(2.661, 1e-3));
    });
  });
}

/// Where a test puts [photo] in its [cell], in place of the app.
typedef _Place = ImageLayer Function(ImageLayer photo, Rect cell);

/// A photo turned by [degrees] that just covers its cell from the middle.
_Place _turnedBy(int degrees) => (photo, cell) {
  final turned = photo.copyWith(
    transform: LayerTransform(
      position: cell.center,
      rotation: degrees * math.pi / 180,
    ),
  );
  return turned.copyWith(
    transform: turned.transform.copyWith(scale: _justCovers(turned, cell)),
  );
};

/// A photo zoomed out until it leaves a strip of its cell bare.
ImageLayer _atNineTenths(ImageLayer photo, Rect cell) => photo.copyWith(
  transform: photo.transform.copyWith(scale: photo.transform.scale * 0.9),
);

/// A new collage with a photo of [path] in every cell, as the app makes it.
Project _collage(
  GridNode root,
  String path, {
  Size? pixels,
  double border = GridSpec.defaultBorderWidth,
  int side = _side,
  _Place? place,
}) {
  final made = collageFromPhotos(
    List.filled(root.cellCount, (path: path, pixels: pixels ?? _pixels[path])),
    grid: GridSpec(root: root, borderWidth: border, outerMargin: border),
    width: side,
    height: side,
    name: 'Collage',
    photoLabel: 'Photo',
  );
  if (place == null) return made;
  return made.copyWith(
    frames: [
      made.currentFrame.copyWith(
        layers: [
          for (final (photo, cell) in _photosIn(made)) place(photo, cell),
        ],
      ),
    ],
  );
}

/// Every layout with photos of every shape.
Iterable<(String, Project)> _collages({_Place? place}) sync* {
  for (var n = kMinGridPhotos; n <= kMaxGridPhotos; n++) {
    for (final template in gridTemplatesFor(n)) {
      for (final path in _pixels.keys) {
        yield (
          '$n photos $path, ${template.label}',
          _collage(template.root, path, place: place),
        );
      }
    }
  }
}

/// Every collage and every other layout of its count.
Iterable<({String name, Project start, GridNode to})> _ways({
  _Place? place,
}) sync* {
  for (final (name, start) in _collages(place: place)) {
    for (final other in gridTemplatesFor(start.grid!.cellCount)) {
      if (other.root == start.grid!.root) continue;
      yield (name: '$name to ${other.label}', start: start, to: other.root);
    }
  }
}

/// Two columns without a border, the right one with a landscape photo at 1.5
/// times its cover, centred on [at].
Project _twoColumnsWith(Offset at) => _collage(
  _sideBySide,
  _landscape,
  border: 0,
  place: (photo, _) => photo.cellId == 'c0'
      ? photo
      : photo.copyWith(
          transform: LayerTransform(position: at, scale: 1.5 * _side / 330),
        ),
);

Layer _right(Project project) => project.currentFrame.layers.last;

void _expectPlaced(Layer layer, Offset at, double scale) {
  expect(layer.cellId, 'c1');
  expect(layer.transform.position.dx, closeTo(at.dx, 1e-6));
  expect(layer.transform.position.dy, closeTo(at.dy, 1e-6));
  expect(layer.transform.scale, closeTo(scale, 1e-9));
}

Map<String, Rect> _cellsOf(Project project) => layoutGrid(
  project.grid!,
  Size(project.canvasWidth.toDouble(), project.canvasHeight.toDouble()),
).cells;

Iterable<(ImageLayer, Rect)> _photosIn(Project project) {
  final cells = _cellsOf(project);
  return [
    for (final layer in project.currentFrame.layers)
      (layer as ImageLayer, cells[layer.cellId]!),
  ];
}

/// The corners of [cell] from the centre [from], along the axes of a photo that
/// is turned by [rotation].
Iterable<Offset> _corners(Rect cell, Offset from, double rotation) {
  final c = math.cos(rotation);
  final s = math.sin(rotation);
  return [cell.topLeft, cell.topRight, cell.bottomLeft, cell.bottomRight].map((
    corner,
  ) {
    final d = corner - from;
    return Offset(d.dx * c + d.dy * s, d.dy * c - d.dx * s);
  });
}

/// The cells of [project] with a corner outside their photo. A cell without an
/// area is one of them: nothing there says that the photo covers.
List<String> _bare(Project project, [Map<String, Size> pixels = _pixels]) => [
  for (final (photo, cell) in _photosIn(project))
    if (cell.isEmpty || !_covers(photo, cell, pixels[photo.assetPath]!))
      '${photo.cellId} is bare',
];

bool _covers(ImageLayer photo, Rect cell, Size pixels) {
  final size = layerLogicalSize(photo, imagePixels: pixels);
  final t = photo.transform;
  return _corners(cell, t.position, t.rotation).every(
    (corner) =>
        corner.dx.abs() <= size.width / 2 + 1e-6 &&
        corner.dy.abs() <= size.height / 2 + 1e-6,
  );
}

/// The scale at which [photo], turned as it is, just covers [cell] from its
/// middle.
double _justCovers(ImageLayer photo, Rect cell) {
  final unit = layerLogicalSize(
    photo,
    imagePixels: _pixels[photo.assetPath],
    scale: 1,
  );
  return _corners(cell, cell.center, photo.transform.rotation)
      .map(
        (corner) => math.max(
          2 * corner.dx.abs() / unit.width,
          2 * corner.dy.abs() / unit.height,
        ),
      )
      .reduce(math.max);
}

/// The cover of [cell] by the left half of [photo].
double _halfCover(ImageLayer photo, Rect cell) {
  final pixels = _pixels[photo.assetPath]!;
  return photoCoverScale(
    Size(pixels.width / 2, pixels.height),
    cell.width,
    cell.height,
  );
}

bool _near(double a, double b) => (a / b - 1).abs() < 1e-9;

/// The photos of [now] that are not where they were in [start].
List<String> _notBack(Project now, Project start) {
  final layers = now.currentFrame.layers;
  final before = start.currentFrame.layers;
  if (layers.length != before.length) return [', ${layers.length} layers'];
  return [
    for (final (i, layer) in layers.indexed)
      if (layer.cellId != before[i].cellId ||
          !_near(layer.transform.scale, before[i].transform.scale) ||
          layer.transform.rotation != before[i].transform.rotation ||
          (layer.transform.position - before[i].transform.position).distance >
              1e-6)
        ' and back: ${layer.name} in ${layer.cellId} at '
            '${layer.transform.toJson()}, was ${before[i].transform.toJson()}',
  ];
}
