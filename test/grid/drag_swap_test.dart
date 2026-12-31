import 'dart:io';

import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/rendering/canvas_geometry.dart';
import 'package:chromis/core/theme/app_tokens.dart';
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

/// Dragging a collage photo onto another one swaps them, with real fingers on
/// the real [EditorCanvas] (#131).
///
/// The cell under the finger takes the photo. The photo itself is held at its
/// cell's clamp, so a rule about where the PHOTO is works in some layouts with
/// some photos only, and these tests are over layouts and photo shapes for that
/// reason.
///
/// Two things here are deliberate. The canvas is 1080 wide and shown at 400, so
/// a point left in screen pixels lands in the wrong cell. And the photos are
/// real files, because the canvas reads their shape from the file: until it
/// has, and for a path that does not exist, every photo counts as square.
void main() {
  const shapes = {
    '3:4': Size(300, 400),
    '1:1': Size(300, 300),
    '4:3': Size(400, 300),
    '16:9': Size(480, 270),
  };
  late Directory tmp;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('chromis_drag_swap');
    for (final MapEntry(key: name, value: size) in shapes.entries) {
      _file(tmp, name).writeAsBytesSync(
        img.encodePng(
          img.Image(width: size.width.toInt(), height: size.height.toInt()),
        ),
      );
    }
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  // The composition's own decode has no part in this; the canvas reads the
  // header of the file by itself.
  setUp(() {
    ProjectCanvas.fileExists = (_) => false;
    ProjectCanvas.existsCache.clear();
  });
  tearDown(() {
    ProjectCanvas.fileExists = ProjectCanvas.defaultFileExists;
    ProjectCanvas.existsCache.clear();
  });

  /// A new collage of [count] photos of one [shape], as the app makes it, with
  /// the cell [empty] left without its photo.
  Future<_Board> open(
    WidgetTester tester,
    int count, {
    String shape = '4:3',
    String? layout,
    String? empty,
    double cornerRadius = 0,
  }) async {
    final templates = gridTemplatesFor(count);
    final template = layout == null
        ? templates.first
        : templates.singleWhere((t) => t.label == layout);
    final pixels = shapes[shape]!;
    final photo = (path: _file(tmp, shape).path, pixels: pixels);
    final full = collageFromPhotos(
      List.filled(count, photo),
      grid: GridSpec(root: template.root, cornerRadius: cornerRadius),
      width: _side.toInt(),
      height: _side.toInt(),
      name: 'Collage',
      photoLabel: 'Photo',
    );
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container
        .read(editorControllerProvider.notifier)
        .loadProject(
          full.copyWith(
            frames: [
              full.currentFrame.copyWith(
                layers: [
                  for (final layer in full.currentFrame.layers)
                    if (layer.cellId != empty) layer,
                ],
              ),
            ],
          ),
        );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: SizedBox.square(
                dimension: _shown,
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
    final board = _Board(tester, container, pixels);
    await board.untilMeasured();
    return board;
  }

  group('the photo goes to the cell under the finger', () {
    for (final count in [2, 3, 4, 5]) {
      for (final shape in ['3:4', '1:1', '4:3']) {
        testWidgets('$count photos of $shape, default layout', (tester) async {
          final board = await open(tester, count, shape: shape);

          await board.drag([board.at('c0'), board.at('c1')]);

          expect(board.cellIds, [
            'c1',
            'c0',
            for (var i = 2; i < count; i++) 'c$i',
          ]);
          board.expectCellsCovered();
        });
      }
    }

    testWidgets('near the border, though its centre asks for less', (
      tester,
    ) async {
      final board = await open(tester, 4);

      await board.drag([
        board.at('c0', x: 1) - const Offset(45, 0),
        board.at('c1', x: 0) + const Offset(25, 0),
      ]);

      expect(board.cellIds, ['c1', 'c0', 'c2', 'c3']);
    });

    testWidgets('not to the one its centre would be over', (tester) async {
      final board = await open(tester, 4, layout: 'Big top');

      await board.drag([
        board.at('c0', x: 0.75),
        board.at('c3', x: 0.25, y: 0.75),
      ]);

      expect(board.cellIds, ['c3', 'c1', 'c2', 'c0']);
    });

    testWidgets('an empty one too', (tester) async {
      final board = await open(tester, 4, empty: 'c1');

      await board.drag([board.at('c0'), board.at('c1')]);

      expect(board.cellIds, ['c1', 'c2', 'c3']);
      board.expectCellsCovered();
    });
  });

  group('nothing is swapped when', () {
    testWidgets(
      'the finger stays in the cell, however far the photo is panned',
      (tester) async {
        // The middle cell shows a quarter of a 4:3 photo. All of it has to be
        // within reach, so the last stroke must end at the photo's own edge.
        final board = await open(tester, 3, layout: 'Columns');

        for (var stroke = 0; stroke < 8; stroke++) {
          await board.drag([board.at('c1', x: 0.2), board.at('c1', x: 0.85)]);
          expect(board.cellIds, ['c0', 'c1', 'c2'], reason: 'stroke $stroke');
        }

        expect(
          board.rectOf(board.layers[1]).left,
          moreOrLessEquals(board.cells['c1']!.left, epsilon: 0.01),
        );
        board.expectCellsCovered();
      },
    );

    testWidgets('the finger comes back before it lifts', (tester) async {
      final board = await open(tester, 4);

      await board.drag([
        board.at('c0'),
        board.at('c1'),
        board.at('c0', x: 0.6),
      ]);

      expect(board.cellIds, ['c0', 'c1', 'c2', 'c3']);
      board.expectCellsCovered();
    });

    testWidgets('it lifts outside the canvas or on the border', (tester) async {
      final board = await open(tester, 4, shape: '16:9');

      await board.drag([
        board.at('c0'),
        board.at('c1'),
        board.at('c1', x: 1) + const Offset(60, 0),
      ]);
      expect(board.cellIds, ['c0', 'c1', 'c2', 'c3'], reason: 'outside');

      final border = Offset.lerp(
        board.at('c0', x: 1),
        board.at('c1', x: 0),
        0.5,
      )!;
      await board.drag([board.at('c0'), board.at('c1'), border]);
      expect(board.cellIds, ['c0', 'c1', 'c2', 'c3'], reason: 'on the border');
    });

    testWidgets('the drag began in an empty cell', (tester) async {
      // Such a drag moves the selected photo, wherever that one is.
      final board = await open(tester, 4, empty: 'c1');
      board.controller.selectLayer(board.layers.first.id);
      await tester.pump();

      await board.drag([board.at('c1', x: 0.3), board.at('c1', x: 0.7)]);

      expect(board.cellIds, ['c0', 'c2', 'c3']);
    });

    testWidgets('a pinch wanders over the border', (tester) async {
      final board = await open(tester, 4);
      final left = board.at('c0') - const Offset(40, 0);
      final right = board.at('c0') + const Offset(40, 0);
      final still = await tester.startGesture(left);
      final moving = await tester.startGesture(right);

      for (var i = 1; i <= 10; i++) {
        await moving.moveTo(right + Offset(22.0 * i, 0));
        await tester.pump(_frame);
        expect(board.mark, findsNothing);
      }
      // Otherwise nothing here would tell one finger from two.
      expect(
        board.cellAt(Offset.lerp(left, right + const Offset(220, 0), 0.5)!),
        'c1',
      );
      await moving.up();
      await still.up();
      await tester.pump();

      expect(board.cellIds, ['c0', 'c1', 'c2', 'c3']);
    });

    testWidgets('a second finger lands during the drag', (tester) async {
      final board = await open(tester, 4);
      final first = await tester.startGesture(board.at('c0'));
      await board.glide(first, board.at('c0'), board.at('c1'));
      expect(board.mark, findsOneWidget);

      final second = await tester.startGesture(board.at('c3'));
      await tester.pump();
      expect(board.cellIds, ['c0', 'c1', 'c2', 'c3'], reason: 'on landing');
      expect(board.mark, findsNothing);

      await second.up();
      await first.up();
      await tester.pump();
      expect(board.cellIds, ['c0', 'c1', 'c2', 'c3'], reason: 'on lifting');
    });

    testWidgets('the system takes the touch away', (tester) async {
      final board = await open(tester, 4);
      final finger = await tester.startGesture(board.at('c0'));
      await board.glide(finger, board.at('c0'), board.at('c1'));
      expect(board.mark, findsOneWidget);

      await finger.cancel();
      await tester.pump();

      expect(board.cellIds, ['c0', 'c1', 'c2', 'c3']);
      expect(board.mark, findsNothing);
    });
  });

  testWidgets('a touch that outlives the canvas is taken away quietly', (
    tester,
  ) async {
    final board = await open(tester, 4);
    final finger = await tester.startGesture(board.at('c0'));
    await board.glide(finger, board.at('c0'), board.at('c1'));

    await tester.pumpWidget(const SizedBox.shrink());
    await finger.cancel();

    expect(tester.takeException(), isNull);
  });

  group('one Undo takes the drag back', () {
    testWidgets('with the pan before the swap', (tester) async {
      final board = await open(tester, 4);
      final untouched = board.project;
      await board.drag([board.at('c0', x: 0.75), board.at('c0', x: 0.3)]);
      final before = board.project;
      expect(before, isNot(untouched));

      final finger = await tester.startGesture(board.at('c0'));
      await board.glide(finger, board.at('c0'), board.at('c1'));
      // There is a pan to fold, or this would be the next test.
      expect(board.project, isNot(before));
      await finger.up();
      await tester.pump();
      final swapped = board.project;
      expect(board.cellIds, ['c1', 'c0', 'c2', 'c3']);

      // The next edit of the same photo is a step of its own.
      final photo = board.layers.first;
      board.controller.updateTransform(
        photo.id,
        photo.transform.copyWith(rotation: 0.1),
      );
      expect(board.project, isNot(swapped));

      board.controller.undo();
      expect(board.project, swapped);
      board.controller.undo();
      expect(board.project, before);
      board.controller.undo();
      expect(board.project, untouched);
      expect(board.controller.canUndo, isFalse);
    });

    testWidgets('with no room to pan', (tester) async {
      final board = await open(tester, 4, shape: '1:1');
      final before = board.project;

      final finger = await tester.startGesture(board.at('c0'));
      await board.glide(finger, board.at('c0'), board.at('c1'));
      expect(board.project, before);
      await finger.up();
      await tester.pump();
      expect(board.cellIds, ['c1', 'c0', 'c2', 'c3']);

      board.controller.undo();
      expect(board.project, before);
      expect(board.controller.canUndo, isFalse);
    });
  });

  testWidgets('the cell that would take the photo is outlined', (tester) async {
    // Square photos: with no room to pan nothing in the document changes, so
    // the outline is there only if it rebuilds the canvas by itself.
    final board = await open(tester, 4, shape: '1:1', cornerRadius: 40);
    final finger = await tester.startGesture(board.at('c0'));
    await board.glide(finger, board.at('c0'), board.at('c0', x: 0.8));
    expect(board.mark, findsNothing, reason: 'in its own cell');

    await board.glide(finger, board.at('c0', x: 0.8), board.at('c1'));
    expect(board.mark, findsOneWidget, reason: 'over another cell');
    expect(
      tester.getRect(board.mark),
      rectMoreOrLessEquals(board.shownRect('c1'), epsilon: 0.01),
    );
    final box = tester.widget<DecoratedBox>(
      find.descendant(of: board.mark, matching: find.byType(DecoratedBox)),
    );
    final decoration = box.decoration as BoxDecoration;
    expect(
      decoration.border!.top.color,
      tester.element(board.mark).colors.magenta,
    );
    // The shape the cell is clipped to.
    expect(decoration.borderRadius, BorderRadius.circular(40 * _scale));

    await board.glide(finger, board.at('c1'), board.at('c3'));
    expect(
      tester.getRect(board.mark),
      rectMoreOrLessEquals(board.shownRect('c3'), epsilon: 0.01),
      reason: 'it follows the finger',
    );

    await board.glide(finger, board.at('c3'), board.at('c0'));
    expect(board.mark, findsNothing, reason: 'back in its own cell');

    await board.glide(finger, board.at('c0'), board.at('c1'));
    expect(board.mark, findsOneWidget);
    await finger.up();
    await tester.pump();
    expect(board.mark, findsNothing, reason: 'after the drop');
  });
}

/// The canvas in its own units, and as wide as it is shown.
const _side = 1080.0;
const _shown = 400.0;
const _scale = _shown / _side;

const _frame = Duration(milliseconds: 16);

File _file(Directory dir, String shape) =>
    File('${dir.path}/${shape.replaceFirst(':', 'x')}.png');

/// A collage on screen, with fingers on it.
class _Board {
  _Board(this.tester, this.container, this.pixels);

  final WidgetTester tester;
  final ProviderContainer container;

  /// The size of every photo's file.
  final Size pixels;

  EditorController get controller =>
      container.read(editorControllerProvider.notifier);
  Project get project => container.read(editorControllerProvider).project;
  List<Layer> get layers => project.currentFrame.layers;

  /// The cell of each photo, in the photos' own order.
  List<String?> get cellIds => [for (final layer in layers) layer.cellId];

  GridLayout get _layout => layoutGrid(project.grid!, const Size.square(_side));
  Map<String, Rect> get cells => _layout.cells;

  Offset get _origin => tester.getTopLeft(find.byType(EditorCanvas));

  /// The screen point at ([x], [y]) of [cell], as shares of it.
  Offset at(String cell, {double x = 0.5, double y = 0.5}) {
    final rect = shownRect(cell);
    return rect.topLeft + Offset(rect.width * x, rect.height * y);
  }

  Rect shownRect(String cell) => scaleRect(cells[cell]!, _scale).shift(_origin);

  String? cellAt(Offset point) => _layout.cellAt((point - _origin) / _scale);

  Finder get mark => find.byKey(const ValueKey('grid-drop-target'));

  /// Where [layer] is on the canvas, the part outside its cell included.
  Rect rectOf(Layer layer) {
    final size = layerLogicalSize(layer, imagePixels: pixels);
    return Rect.fromCenter(
      center: layer.transform.position,
      width: size.width,
      height: size.height,
    );
  }

  void expectCellsCovered() {
    for (final layer in layers) {
      final photo = rectOf(layer).inflate(0.01);
      final cell = cells[layer.cellId]!;
      expect(
        photo.expandToInclude(cell),
        photo,
        reason: '${layer.name} in ${layer.cellId}',
      );
    }
  }

  /// Waits until the canvas has read the photos' size, and proves it by the
  /// selection frame, which has the photo's shape.
  Future<void> untilMeasured() async {
    controller.selectLayer(layers.first.id);
    await tester.pump();
    final frame = find.byWidgetPredicate(
      (w) =>
          w is CustomPaint && '${w.painter.runtimeType}' == '_SelectionPainter',
    );
    final photo = rectOf(layers.first).size * _scale;
    // The frame stands 10 px off the photo on every side.
    final measured = Size(photo.width + 20, photo.height + 20);
    bool arrived() =>
        (tester.getSize(frame) - measured as Offset).distance < 0.01;
    for (var round = 0; round < 500 && !arrived(); round++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(arrived(), isTrue, reason: 'the size of the photos never arrived');
    controller.selectLayer(null);
    await tester.pump();
  }

  /// One finger down on the first of [stops], over the others in turn, and up.
  Future<void> drag(List<Offset> stops) async {
    final finger = await tester.startGesture(stops.first);
    for (var i = 1; i < stops.length; i++) {
      await glide(finger, stops[i - 1], stops[i]);
    }
    await finger.up();
    await tester.pump();
  }

  /// [finger] from [from] to [to], a frame for every step.
  Future<void> glide(TestGesture finger, Offset from, Offset to) async {
    for (var i = 1; i <= 10; i++) {
      await finger.moveTo(Offset.lerp(from, to, i / 10)!);
      await tester.pump(_frame);
    }
  }
}
