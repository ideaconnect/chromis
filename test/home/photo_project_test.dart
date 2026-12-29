import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/grid/grid_templates.dart';
import 'package:chromis/features/home/photo_project.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// The projects Home makes of imported photos, without the editor's controller
/// (#122). A collage has to come out as if the editor had placed the photos.
void main() {
  Project fromPhoto(Size? pixels, {String photoLabel = 'Photo'}) =>
      projectFromPhoto(
        (path: '/a.jpg', pixels: pixels),
        name: 'Untitled',
        photoLabel: photoLabel,
      );

  final twoCells = GridSpec(root: gridTemplatesFor(2).first.root);

  Project collage(
    List<ImportedPhoto> photos, {
    GridSpec? grid,
    String photoLabel = 'Photo',
  }) => collageFromPhotos(
    photos,
    grid: grid ?? twoCells,
    width: 1080,
    height: 1350,
    name: 'Untitled',
    photoLabel: photoLabel,
  );

  List<ImageLayer> layersOf(Project project) =>
      project.currentFrame.layers.cast<ImageLayer>();

  group('a photo', () {
    test('gives the canvas its size and fills it', () {
      final project = fromPhoto(const Size(800, 600));
      expect((project.canvasWidth, project.canvasHeight), (800, 600));
      expect(project.name, 'Untitled');
      expect(project.grid, isNull);
      final photo = layersOf(project).single;
      expect(photo.assetPath, '/a.jpg');
      expect(photo.name, 'Photo');
      expect(photo.cellId, isNull);
      expect(photo.transform.position, const Offset(400, 300));
      expect(photo.transform.scale, 800 / 440);
    });

    test('of unknown size is centred on a default canvas, unscaled', () {
      final project = fromPhoto(null);
      expect((project.canvasWidth, project.canvasHeight), (1080, 1080));
      final photo = layersOf(project).single;
      expect(photo.transform.position, const Offset(540, 540));
      expect(photo.transform.scale, 1);
    });
  });

  group('a collage', () {
    test('has the photos where the editor puts them', () {
      const photos = <ImportedPhoto>[
        (path: '/a.jpg', pixels: Size(4000, 3000)),
        (path: '/b.jpg', pixels: null),
        (path: '/c.jpg', pixels: Size(600, 900)),
      ];
      // Cells of different sizes.
      final grid = GridSpec(root: gridTemplatesFor(3)[2].root);
      final made = collage(photos, grid: grid);
      expect((made.canvasWidth, made.canvasHeight), (1080, 1350));
      expect(made.grid, grid);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final controller = container.read(editorControllerProvider.notifier)
        ..loadProject(collage(const [], grid: grid));
      for (final (i, photo) in photos.indexed) {
        controller.addPhotoToCell(
          assetPath: photo.path,
          cellId: grid.cellIds[i],
          pixels: photo.pixels,
        );
      }
      List<Object?> seen(ImageLayer layer) => [
        layer.name,
        layer.assetPath,
        layer.cellId,
        layer.transform,
      ];
      expect(
        layersOf(made).map(seen),
        layersOf(container.read(editorControllerProvider).project).map(seen),
      );
    });

    test('leaves out the photos beyond its last cell', () {
      final project = collage(const [
        (path: '/a.jpg', pixels: null),
        (path: '/b.jpg', pixels: null),
        (path: '/c.jpg', pixels: null),
      ]);
      expect(layersOf(project).map((l) => l.assetPath), ['/a.jpg', '/b.jpg']);
    });

    test('without photos is empty', () {
      final project = collage(const []);
      expect(layersOf(project), isEmpty);
      expect(project.frames, hasLength(1));
    });
  });

  test('the label names the photos, numbered from the second one', () {
    expect(
      layersOf(fromPhoto(null, photoLabel: 'Zdjęcie')).single.name,
      'Zdjęcie',
    );
    final project = collage(const [
      (path: '/a.jpg', pixels: null),
      (path: '/b.jpg', pixels: null),
    ], photoLabel: 'Zdjęcie');
    expect(layersOf(project).map((l) => l.name), ['Zdjęcie', 'Zdjęcie 2']);
  });

  test('the photos have ids of their own, also beside a layer that the editor '
      'adds', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(editorControllerProvider.notifier)
      ..loadProject(
        collage(const [
          (path: '/a.jpg', pixels: null),
          (path: '/b.jpg', pixels: null),
        ]),
      )
      ..addTextLayer()
      ..addTextLayer();
    final ids = container
        .read(editorControllerProvider)
        .layers
        .map((l) => l.id)
        .toSet();
    expect(ids, hasLength(4));
  });
}
