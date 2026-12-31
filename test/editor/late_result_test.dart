import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:chromis/core/models/frame.dart';
import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/rendering/resample.dart';
import 'package:chromis/core/settings/settings_store.dart';
import 'package:chromis/core/theme/app_theme.dart';
import 'package:chromis/core/widgets/gradient_button.dart';
import 'package:chromis/core/widgets/pill_chip.dart';
import 'package:chromis/features/editor/editor_screen.dart';
import 'package:chromis/features/editor/image_resize.dart';
import 'package:chromis/features/editor/services/image_import.dart';
import 'package:chromis/features/editor/services/photo_resampler.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/editor/state/editor_tool.dart';
import 'package:chromis/features/editor/widgets/editor_canvas.dart';
import 'package:chromis/features/editor/widgets/project_canvas.dart';
import 'package:chromis/features/go_pro/iap.dart';
import 'package:chromis/features/grid/grid_templates.dart';
import 'package:chromis/features/home/project_repository.dart';
import 'package:chromis/features/segmentation/ai_capability.dart';
import 'package:chromis/features/segmentation/alpha_mask.dart';
import 'package:chromis/features/segmentation/engines/inpaint/content_fill_engine.dart';
import 'package:chromis/features/segmentation/engines/object/mobile_sam_engine.dart';
import 'package:chromis/features/segmentation/fill_quality.dart';
import 'package:chromis/features/segmentation/mask_store.dart';
import 'package:chromis/features/segmentation/seg_model.dart';
import 'package:chromis/features/segmentation/segmentation_engine.dart';
import 'package:chromis/features/segmentation/segmentation_registry.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:chromis/l10n/localized_labels.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/surface.dart';

/// Work that is ready only after another project was opened (#103).
///
/// A stroke, a cut-out, a fill, a merge, a resize or an import takes from
/// milliseconds to half a minute, and nothing keeps the user in the project
/// meanwhile. The editor stays mounted while the next project is loaded into
/// the shared document, and layer ids repeat between projects, so a result
/// applied by layer id alone lands on the other project's photo - and autosave
/// writes it to disk.
///
/// Every row drives the real [EditorScreen] twice, with the work held at one
/// step of its way: once with nothing else opened, where the result has to
/// land, and once with Beta loaded before the work is let go, where nothing of
/// it may. The first run is what keeps the second honest: a tap that starts
/// nothing would pass it as well.
void main() {
  final en = lookupAppLocalizations(const Locale('en'));
  final engineName = SegModel.builtin.labelOf(en);

  late Directory fixtures;
  late String alphaPhoto;
  late String betaPhoto;
  late String newPhoto;
  late Uint8List twoBlobs;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    fixtures = Directory.systemTemp.createTempSync('chromis_late');
    Future<String> png(String name, Color color, int w, int h) async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(color, BlendMode.src);
      final image = await recorder.endRecording().toImage(w, h);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('${fixtures.path}/$name')
        ..writeAsBytesSync(data!.buffer.asUint8List());
      return file.path;
    }

    // Beta's photo is a real one too: without it, work that wrongly goes on
    // with Beta's layer would fail in the decode and look dropped.
    alphaPhoto = await png('img_a.png', const Color(0xFF3366AA), 64, 64);
    betaPhoto = await png('img_b.png', const Color(0xFFAA6633), 64, 48);
    newPhoto = await png('img_new.png', const Color(0xFF66AA33), 32, 32);
    twoBlobs = await MaskStore.encodePng(_twoBlobs());
  });

  tearDownAll(() => fixtures.deleteSync(recursive: true));

  ImageLayer photo(String asset, {String id = 'l_1', String? mask}) =>
      ImageLayer(
        id: id,
        name: 'Photo',
        assetPath: asset,
        maskPath: mask,
        transform: const LayerTransform(position: Offset(540, 540), scale: 2),
      );

  Project project(String id, List<Layer> layers, {GridSpec? grid}) =>
      Project.empty(id: id, name: id, createdAt: DateTime(2026)).copyWith(
        frames: [Frame(id: '${id}_f0', layers: layers)],
        grid: grid,
      );

  Project alpha(Directory _) => project('alpha', [photo(alphaPhoto)]);
  Project beta() => project('beta', [photo(betaPhoto)]);

  /// Alpha with its photo cut out to [_twoBlobs], in a mask file of its own.
  Project cutOutAlpha(Directory dir) {
    final mask = File('${dir.path}/mask_alpha.png')..writeAsBytesSync(twoBlobs);
    return project('alpha', [photo(alphaPhoto, mask: mask.path)]);
  }

  /// Alpha with a second photo over the first.
  Project twoPhotos(Directory _) =>
      project('alpha', [photo(alphaPhoto), photo(newPhoto, id: 'l_2')]);

  // ------------------------------------------------- what the user asks for

  /// A stroke across the photo at [y] of its height.
  Future<void> erase(_Editor e, {double y = 0.5}) async {
    e.controller
      ..setTool(EditorTool.erase)
      ..selectLayer('l_1');
    await e.tester.pump();
    await e.tester.dragFrom(e.onPhoto(0.2, y), const Offset(60, 0));
    await e.tester.pump();
  }

  Future<void> cutOutFromPanel(_Editor e) async {
    e.controller
      ..setTool(EditorTool.cutout)
      ..selectLayer('l_1');
    await e.tester.pump();
    await e.tap(find.text(en.removeBackground));
  }

  /// Opens the AI Cut sheet on the photo and runs it.
  Future<void> runSheet(_Editor e, {String id = 'l_1'}) async {
    e.controller.selectLayer(id);
    await e.tester.pump();
    await e.tap(find.text(en.aiCut));
    await e.tap(find.widgetWithText(FilledButton, en.removeBackground));
  }

  /// Asks for a cut-out and waits until it is held, so that the gate holds them
  /// in the order of asking.
  Future<void> askHeld(_Editor e, Future<void> Function() ask) async {
    final held = e.gate.held.length;
    await ask();
    await e.until(() => e.gate.held.length > held, 'the cut-out to be held');
  }

  /// Lets [pass] go and waits for its mask to be on the layer [id]. Answers how
  /// many rounds that took.
  Future<int> land(_Editor e, Completer<void> pass, {String id = 'l_1'}) {
    final saved = e.masks.saved.length;
    pass.complete();
    return e.until(
      () => e.masks.saved.length > saved && e.maskOf(id) == e.masks.saved.last,
      'the mask to land',
    );
  }

  /// The AI Cut sheet, dismissed while its engine runs.
  Future<void> cutOutFromSheet(_Editor e) async {
    await runSheet(e);
    await e.untilHeld();
    expect(find.text(en.engineWorking(engineName)), findsOneWidget);
    await e.tester.tapAt(const Offset(200, 20)); // the scrim
    await e.tester.pump();
    await e.tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(BottomSheet), findsNothing);
  }

  /// A tap on the photo in Remove-object mode, with Fill or Erase chosen. The
  /// tap is on [_twoBlobs]' small blob: on a photo without a mask that is the
  /// subject itself, which goes to the point-prompt engine.
  Future<void> removeObject(_Editor e, {required bool fill}) async {
    e.controller
      ..setTool(EditorTool.cutout)
      ..selectLayer('l_1');
    await e.tester.pump();
    await e.tap(find.text(en.removeObject));
    if (!fill) {
      // The tab beside Fill in: the dock has an "Erase" of its own.
      final tabs = find
          .ancestor(of: find.text(en.fillIn), matching: find.byType(Row))
          .first;
      await e.tap(find.descendant(of: tabs, matching: find.text(en.erase)));
    }
    await e.tester.tapAt(e.onPhoto(55 / 64, 0.5));
    await e.tester.pump();
  }

  Future<void> flatten(_Editor e) async {
    e.controller.setTool(EditorTool.layers);
    await e.tester.pump();
    await e.tap(find.byKey(const ValueKey('flatten-layers')));
  }

  /// Resize image to half its size.
  Future<void> resize(_Editor e) async {
    await e.tap(find.byTooltip(en.canvasAndImageSize));
    await e.tap(find.byKey(const ValueKey('size-mode-image')));
    await e.tap(find.text('50%'));
    await e.tap(find.byKey(const ValueKey('size-sheet-confirm')));
  }

  Future<void> addFromGallery(_Editor e) => e.tap(find.text(en.addLayer));

  /// A tap on the left cell of an empty two-photo grid.
  Future<void> tapCell(_Editor e) async {
    await e.tester.tapAt(e.onCanvas(const Offset(270, 540)));
    await e.tester.pump();
  }

  Future<void> paste(_Editor e) async {
    await e.tap(find.widgetWithText(PillChip, en.add));
    await e.tap(find.text(en.pasteImage));
  }

  // ------------------------------------------------------------------ rows

  /// One kind of work, held at [at].
  ///
  /// [says] are the toasts of a success, [busy] the overlay shown while the
  /// work runs. [landed] tells a finished success apart where "the document
  /// changed" is not enough. [afterLoad] is what the user does in Beta before
  /// the work is let go. With [loadLast] the work is let go first and Beta is
  /// loaded right behind it.
  ///
  /// [failures] are errors the held step can end in instead, with the toast
  /// each gives; the work is run again for every one of them.
  void row(
    String name, {
    required _Step at,
    required Future<void> Function(_Editor e) ask,
    Project Function(Directory dir)? from,
    Project Function()? to,
    List<String> says = const [],
    String? busy,
    bool Function(_Editor e)? landed,
    Future<void> Function(_Editor e)? afterLoad,
    bool loadLast = false,
    Map<Object, String> failures = const {},
  }) {
    Future<void> run(WidgetTester tester, {Object? failure}) async {
      final expected = failure == null ? says : [failures[failure]!];

      Future<_Editor> held() async {
        final e = await _Editor.mount(
          tester,
          from ?? alpha,
          newPhoto: newPhoto,
          at: at,
          failure: failure,
        );
        await ask(e);
        await e.untilHeld();
        expect(e.open, e.loaded, reason: 'held before it changed anything');
        if (busy != null) expect(find.text(busy), findsOneWidget);
        return e;
      }

      // Nothing else is opened: the result lands, and is said and saved.
      var e = await held();
      e.letGo();
      final rounds = await e.until(
        () =>
            e.toasts.length >= expected.length &&
            (busy == null || find.text(busy).evaluate().isEmpty) &&
            (failure != null || (landed?.call(e) ?? e.open != e.loaded)),
        'the work to land in the project it was asked for in',
      );
      expect(e.toasts, expected);
      await tester.pump(_pastSaveDelay);
      if (failure == null) expect(e.savedIds, {'alpha'});
      await e.close();

      // Beta is opened before the result is ready.
      e = await held();
      final other = (to ?? beta)();
      if (loadLast) {
        e.letGo();
        await tester.pump();
      }
      e.controller.loadProject(other);
      await tester.pump();
      await afterLoad?.call(e);
      if (!loadLast) e.letGo();
      // As long as it took to land above, twice over: nothing says when work
      // that is dropped has ended.
      await e.rounds(2 * rounds + 10);
      expect(e.open, other, reason: 'Beta is as it was loaded');
      expect(e.toasts, isEmpty, reason: 'a toast would be read as about Beta');
      if (busy != null) expect(find.text(busy), findsNothing);
      await tester.pump(_pastSaveDelay);
      expect(e.savedIds, isNot(contains('beta')));

      // The next edit of Beta is the first moment anything Alpha's editor
      // queued for deletion could be deleted.
      e.controller.addTextLayer();
      await e.rounds(5);
      for (final layer in e.loaded.currentFrame.layers) {
        if (layer case ImageLayer(maskPath: final mask?)) {
          expect(File(mask).existsSync(), isTrue, reason: 'Alpha needs it');
        }
      }
      await tester.pump(_pastSaveDelay);
      expect(e.savedIds, contains('beta'), reason: 'an edit is still saved');
      await e.close();
    }

    testWidgets(name, run);
    for (final MapEntry(key: error, value: toast) in failures.entries) {
      testWidgets(
        '$name, failing with "$toast"',
        (tester) => run(tester, failure: error),
      );
    }
  }

  const broken = FileSystemException('held');
  const noEngine = SegmentationException('held');

  group('dropped once another project is open:', () {
    row(
      'an erase stroke',
      at: _Step.maskSave,
      ask: erase,
      failures: {broken: en.brushFailed},
    );

    row(
      'an erase stroke on a cut-out photo, and its mask file stays',
      at: _Step.maskSave,
      from: cutOutAlpha,
      ask: erase,
    );

    row(
      'two erase strokes, with a photo of the other project selected',
      at: _Step.maskSave,
      ask: (e) async {
        await erase(e, y: 0.3);
        await erase(e, y: 0.7);
      },
      landed: (e) => e.masks.saved.length == 2 && e.mask == e.masks.saved.last,
      afterLoad: (e) async {
        e.controller.selectLayer('l_1');
        await e.tester.pump();
      },
    );

    row(
      'a cut-out from the panel',
      at: _Step.cutOut,
      ask: cutOutFromPanel,
      busy: en.removingBackground,
      says: [en.backgroundRemovedWith(engineName)],
      failures: {broken: en.bgRemovalFailed, noEngine: en.bgRemovalUnavailable},
    );

    row(
      'a cut-out from the panel, while its mask is saved',
      at: _Step.maskSave,
      ask: cutOutFromPanel,
      busy: en.removingBackground,
      says: [en.backgroundRemovedWith(engineName)],
    );

    row(
      'a cut-out from the sheet, dismissed meanwhile',
      at: _Step.cutOut,
      from: cutOutAlpha,
      ask: cutOutFromSheet,
      busy: en.removingBackground,
      says: [en.backgroundRemovedWith(engineName)],
      failures: {broken: en.bgRemovalFailed, noEngine: en.bgRemovalUnavailable},
    );

    row(
      'a cut-out from the sheet, while its mask is saved',
      at: _Step.maskSave,
      from: cutOutAlpha,
      ask: cutOutFromSheet,
      busy: en.removingBackground,
      says: [en.backgroundRemovedWith(engineName)],
      failures: {broken: en.bgRemovalFailed},
    );

    row(
      'Remove object, erasing',
      at: _Step.maskSave,
      from: cutOutAlpha,
      ask: (e) => removeObject(e, fill: false),
      says: [en.objectRemoved],
      failures: {broken: en.objectRemoveFailed},
    );

    row(
      'Remove object, erasing what the object engine finds',
      at: _Step.segmentAt,
      ask: (e) => removeObject(e, fill: false),
      busy: en.findingObject,
      says: [en.objectRemoved],
      failures: {broken: en.objectRemoveFailed},
    );

    row(
      'Remove object, erasing what the object engine finds, while its mask is '
      'saved',
      at: _Step.maskSave,
      ask: (e) => removeObject(e, fill: false),
      busy: en.findingObject,
      says: [en.objectRemoved],
      failures: {broken: en.objectRemoveFailed},
    );

    row(
      'Remove object, filling',
      at: _Step.fill,
      from: cutOutAlpha,
      ask: (e) => removeObject(e, fill: true),
      busy: en.fillingBackground,
      says: [en.objectFilled],
      failures: {broken: en.fillUnavailable},
    );

    row(
      'Remove object, filling, while the filled photo is stored',
      at: _Step.storeBytes,
      from: cutOutAlpha,
      ask: (e) => removeObject(e, fill: true),
      busy: en.fillingBackground,
      says: [en.objectFilled],
    );

    row(
      'Remove object, erasing because the fill failed, while its mask is saved',
      at: _Step.maskSave,
      from: cutOutAlpha,
      ask: (e) {
        e.gate.broken = _Step.fill;
        return removeObject(e, fill: true);
      },
      busy: en.fillingBackground,
      says: [en.fillUnavailable],
    );

    row(
      'Flatten',
      at: _Step.storeBytes,
      from: (_) =>
          project('alpha', [photo(alphaPhoto), photo(newPhoto, id: 'l_2')]),
      to: () => project('beta', [photo(betaPhoto), photo(newPhoto, id: 'l_2')]),
      ask: flatten,
      busy: en.mergingLayers,
      says: [en.flattenedLayers(2)],
      failures: {broken: en.mergeFailed},
    );

    row(
      'Resize image',
      at: _Step.resample,
      ask: resize,
      busy: en.resizingImage,
      says: [en.imageResizedTo(540, 540)],
      failures: {broken: en.imageResizeFailed},
    );

    row(
      'Resize image that waits behind a stroke',
      at: _Step.maskSave,
      ask: (e) async {
        await erase(e);
        await e.untilHeld();
        await resize(e);
      },
      busy: en.resizingImage,
      landed: (e) => e.mask != null && e.open.canvasWidth == 540,
      says: [en.imageResizedTo(540, 540)],
    );

    row(
      'a photo from the gallery',
      at: _Step.pick,
      ask: addFromGallery,
      failures: {broken: en.importPhotoFailed},
    );

    row(
      'a pasted image',
      at: _Step.paste,
      ask: paste,
      failures: {broken: en.pasteFailed},
    );

    final grid = GridSpec(root: gridTemplatesFor(2).first.root);
    row(
      'a photo for the tapped grid cell',
      at: _Step.pick,
      from: (_) => project('alpha', const [], grid: grid),
      to: () => project('beta', const [], grid: grid),
      ask: tapCell,
      failures: {broken: en.importPhotoFailed},
    );

    // The picker has answered and only the photo's size is still being read:
    // that is real file I/O, which cannot end before the test's next round.
    row(
      'a photo for the tapped grid cell, while its size is read',
      at: _Step.pick,
      from: (_) => project('alpha', const [], grid: grid),
      to: () => project('beta', const [], grid: grid),
      ask: tapCell,
      loadLast: true,
    );

    row(
      'a photo for the first empty grid cell, while its size is read',
      at: _Step.pick,
      from: (_) => project('alpha', const [], grid: grid),
      to: () => project('beta', const [], grid: grid),
      ask: addFromGallery,
      loadLast: true,
    );

    row(
      'the first photo of a blank project, while its size is read',
      at: _Step.pick,
      from: (_) => project('alpha', const []),
      to: () => project('beta', const []),
      ask: addFromGallery,
      loadLast: true,
    );
  });

  testWidgets('work asked for in a project loaded into the mounted editor '
      'lands there', (tester) async {
    final e = await _Editor.mount(tester, alpha, newPhoto: newPhoto);
    final other = beta();
    e.controller.loadProject(other);
    await tester.pump();

    await erase(e);
    await e.until(() => e.mask != null, 'the stroke to land in Beta');

    await tester.pump(_pastSaveDelay);
    expect(e.savedIds, {'beta'});
    await e.close();
  });

  // Opening the same project again is how a dropped result could still get
  // through: same layer id, same photo file, no mask - to the editor's working
  // mask that is the layer it was painting on.
  for (final (name, at, ask)
      in <(String, _Step, Future<void> Function(_Editor))>[
        ('stroke', _Step.maskSave, (e) => erase(e, y: 0.2)),
        ('removal', _Step.maskSave, (e) => removeObject(e, fill: false)),
      ]) {
    testWidgets('a dropped $name does not come back with the next stroke once '
        'its project is opened again', (tester) async {
      final e = await _Editor.mount(tester, alpha, newPhoto: newPhoto, at: at);
      await ask(e);
      await e.untilHeld();
      e.controller.loadProject(e.loaded);
      await tester.pump();
      e.letGo();
      await e.rounds(5);
      expect(e.mask, isNull);

      await erase(e, y: 0.8);
      await e.until(() => e.mask != null, 'the next stroke to land');
      final mask = await tester.runAsync(() => e.masks.load(e.mask!));
      int rowMin(double y) => [
        for (var x = 0; x < 64; x++) mask!.at(x, (y * 64).floor()),
      ].reduce((a, b) => a < b ? a : b);
      expect(rowMin(0.8), lessThan(16), reason: 'the next stroke');
      expect(rowMin(0.2), 255, reason: 'the dropped stroke');
      expect(rowMin(0.5), 255, reason: 'the dropped removal');
      await e.close();
    });
  }

  group(
    'a layer deleted while its cut-out runs is all the toast speaks of:',
    () {
      for (final (name, ask) in [
        ('panel', cutOutFromPanel),
        ('dismissed sheet', cutOutFromSheet),
      ]) {
        testWidgets(name, (tester) async {
          final e = await _Editor.mount(
            tester,
            alpha,
            newPhoto: newPhoto,
            at: _Step.cutOut,
          );
          await ask(e);
          await e.untilHeld();
          e.controller.removeLayer('l_1');
          e.letGo();
          final rounds = await e.until(
            () => e.toasts.isNotEmpty,
            'the toast about the layer',
          );
          await e.rounds(rounds + 10);
          expect(e.toasts, [en.layerGoneCutoutDiscarded]);
          expect(e.open.currentFrame.layers, isEmpty);
          await e.close();
        });
      }
    },
  );

  // The same project is not enough: the layer has to be the one the work read
  // (#115). Every case holds the work at its last step, after everything else
  // it waits for, and changes the layer through the controller.
  group('dropped once the layer it read has changed:', () {
    /// [before] is the set-up, whose toasts do not count and of whose steps
    /// [skip] pass. [says] is what the drop says, and [after] goes on from it.
    ///
    /// As in [row], a first run without the [change] shows that the work lands,
    /// and how long that takes.
    void changed(
      String name, {
      required _Step at,
      required Future<void> Function(_Editor e) ask,
      required void Function(_Editor e) change,
      Project Function(Directory dir)? from,
      Future<void> Function(_Editor e)? before,
      int skip = 0,
      List<String> says = const [],
      Future<void> Function(_Editor e)? after,
    }) {
      testWidgets(name, (tester) async {
        Future<(_Editor, Project)> held() async {
          final e = await _Editor.mount(
            tester,
            from ?? alpha,
            newPhoto: newPhoto,
            at: at,
            skip: skip,
          );
          await before?.call(e);
          final start = e.open;
          e.toasts.clear();
          await ask(e);
          await e.untilHeld();
          expect(e.open, start, reason: 'held before it changed anything');
          return (e, start);
        }

        var (e, start) = await held();
        e.letGo();
        final rounds = await e.until(() => e.open != start, 'the work to land');
        await e.close();

        (e, start) = await held();
        change(e);
        await tester.pump();
        final left = e.open;
        final canRedo = e.canRedo;
        expect(left, isNot(start));
        e.letGo();
        await e.rounds(2 * rounds + 10);
        expect(e.open, left, reason: 'the project is as the user left it');
        expect(e.canRedo, canRedo);
        expect(e.toasts, says);
        await after?.call(e);
        await e.close();
      });
    }

    void undo(_Editor e) {
      e.controller.undo();
      expect(e.canRedo, isTrue);
    }

    void deletePhoto(_Editor e) => e.controller.removeLayer('l_1');

    Future<void> landed(_Editor e, Future<void> Function() ask) async {
      final start = e.open;
      await ask();
      await e.until(() => e.open != start, 'the set-up to land');
    }

    Future<void> halfSize(_Editor e) => landed(e, () => resize(e));

    changed(
      'the second stroke, by an undo of the first',
      at: _Step.maskSave,
      skip: 1,
      before: (e) => landed(e, () => erase(e, y: 0.3)),
      ask: (e) => erase(e, y: 0.7),
      change: undo,
    );

    changed(
      'a stroke, by an undo of the resize before it',
      at: _Step.maskSave,
      before: halfSize,
      ask: (e) => erase(e, y: 0.3),
      change: undo,
      after: (e) async {
        await erase(e, y: 0.7);
        await e.until(() => e.mask != null, 'the next stroke to land');
        final mask = await e.readMask();
        expect(Size(mask.width * 1.0, mask.height * 1.0), const Size(64, 64));
        expect(mask.rowMin(0.7), lessThan(16), reason: 'the next stroke');
        expect(mask.rowMin(0.3), 255, reason: 'the dropped stroke');
      },
    );

    changed(
      'Remove object, erasing, by an undo of the stroke before it',
      at: _Step.maskSave,
      from: cutOutAlpha,
      skip: 1,
      before: (e) => landed(e, () => erase(e, y: 0.3)),
      ask: (e) => removeObject(e, fill: false),
      change: undo,
    );

    changed(
      'the second fill, by an undo of the first',
      at: _Step.storeBytes,
      from: cutOutAlpha,
      skip: 1,
      before: (e) async {
        await landed(e, () => removeObject(e, fill: true));
        await e.rounds(5); // until the canvas is free again
      },
      ask: (e) => removeObject(e, fill: true),
      change: undo,
    );

    changed(
      'Flatten, by an undo of the caption it merges',
      at: _Step.storeBytes,
      before: (e) async => e.controller.addTextLayer(),
      ask: flatten,
      change: undo,
      says: [en.mergeFailed],
    );

    changed(
      'a cut-out, by an undo of the resize before it',
      at: _Step.maskSave,
      before: halfSize,
      ask: cutOutFromPanel,
      change: undo,
      says: [en.bgRemovalFailed],
    );

    changed(
      'Remove object, erasing, by its photo being deleted',
      at: _Step.maskSave,
      from: cutOutAlpha,
      ask: (e) => removeObject(e, fill: false),
      change: deletePhoto,
    );

    changed(
      'Remove object, erasing what the object engine finds, by its photo being '
      'deleted',
      at: _Step.maskSave,
      ask: (e) => removeObject(e, fill: false),
      change: deletePhoto,
    );

    changed(
      'Remove object, filling, by its photo being deleted',
      at: _Step.storeBytes,
      from: cutOutAlpha,
      ask: (e) => removeObject(e, fill: true),
      change: deletePhoto,
    );

    changed(
      'Remove object, erasing because the fill failed, by its photo being '
      'deleted',
      at: _Step.maskSave,
      from: cutOutAlpha,
      ask: (e) {
        e.gate.broken = _Step.fill;
        return removeObject(e, fill: true);
      },
      change: deletePhoto,
    );

    changed(
      'Flatten, by one of its photos being hidden',
      at: _Step.storeBytes,
      from: twoPhotos,
      ask: flatten,
      change: (e) => e.controller.toggleVisibility('l_2'),
      says: [en.mergeFailed],
    );

    changed(
      'Flatten, by its photos changing places',
      at: _Step.storeBytes,
      from: twoPhotos,
      ask: flatten,
      change: (e) => e.controller.reorderLayer(0, 1),
      says: [en.mergeFailed],
    );

    // The middle one of three columns becomes the middle one of three rows. Two
    // square photos that just cover it stay as they are, but the picture is
    // high and narrow, and the cell is not any more (#133).
    changed(
      'Flatten, by another layout that leaves its photos alone',
      at: _Step.storeBytes,
      from: (_) => project('alpha', [
        for (final (id, asset) in [('l_1', alphaPhoto), ('l_2', newPhoto)])
          ImageLayer(
            id: id,
            name: 'Photo',
            assetPath: asset,
            cellId: 'c1',
            transform: const LayerTransform(
              position: Offset(540, 540),
              scale: 1056 / 440,
            ),
          ),
      ], grid: GridSpec(root: gridTemplatesFor(3)[0].root)),
      ask: flatten,
      change: (e) {
        final photos = e.open.currentFrame.layers;
        e.controller.setGridTemplate(gridTemplatesFor(3)[1].root);
        expect(e.open.currentFrame.layers, photos);
      },
      says: [en.mergeFailed],
    );
  });

  // An Undo under a cover would take the photo from under work of seconds, or
  // be followed by its result, which clears Redo (#115).
  group('Undo and Redo are off while', () {
    for (final (name, at, from, ask, busy)
        in <
          (
            String,
            _Step,
            Project Function(Directory),
            Future<void> Function(_Editor),
            String,
          )
        >[
          (
            'a photo is resized',
            _Step.resample,
            alpha,
            resize,
            en.resizingImage,
          ),
          (
            'an object is looked for',
            _Step.segmentAt,
            alpha,
            (e) => removeObject(e, fill: false),
            en.findingObject,
          ),
          (
            'an object is filled',
            _Step.fill,
            cutOutAlpha,
            (e) => removeObject(e, fill: true),
            en.fillingBackground,
          ),
          (
            'layers are merged',
            _Step.storeBytes,
            twoPhotos,
            flatten,
            en.mergingLayers,
          ),
          (
            'a background is removed',
            _Step.cutOut,
            alpha,
            cutOutFromPanel,
            en.removingBackground,
          ),
        ]) {
      testWidgets(name, (tester) async {
        final e = await _Editor.mount(tester, from, newPhoto: newPhoto, at: at);
        e.controller
          ..rename('Alpha 1')
          ..rename('Alpha 2')
          ..undo();
        await tester.pump();
        // An empty history greys them out as well.
        expect((e.isLive(_undo), e.isLive(_redo)), (true, true));

        final start = e.open;
        await ask(e);
        await e.untilHeld();
        expect(find.text(busy), findsOneWidget);
        expect((e.isLive(_undo), e.isLive(_redo)), (false, false));

        e.letGo();
        await e.until(
          () => e.open != start && find.text(busy).evaluate().isEmpty,
          'the work to land',
        );
        expect(e.isLive(_undo), isTrue);
        await e.close();
      });
    }
  });

  // One of the two would be dropped, possibly after seconds of work (#115).
  group('Flatten does not start while', () {
    for (final (name, at, ask, busy, says)
        in <(String, _Step, Future<void> Function(_Editor), String, String)>[
          (
            'an object is filled',
            _Step.fill,
            (e) => removeObject(e, fill: true),
            en.fillingBackground,
            en.objectFilled,
          ),
          (
            'a background is removed',
            _Step.cutOut,
            cutOutFromPanel,
            en.removingBackground,
            en.backgroundRemovedWith(engineName),
          ),
        ]) {
      testWidgets(name, (tester) async {
        final e = await _Editor.mount(
          tester,
          twoPhotos,
          newPhoto: newPhoto,
          at: at,
        );
        await ask(e);
        await e.untilHeld();
        await flatten(e);
        await e.rounds(20);
        expect(e.toasts, [busy]);
        expect(e.open, e.loaded);

        e.letGo();
        await e.until(() => e.toasts.length == 2, 'the work to land');
        expect(e.toasts, [busy, says]);
        expect(
          [for (final l in e.open.currentFrame.layers) l.id],
          ['l_1', 'l_2'],
        );
        expect(e.open, isNot(e.loaded));
        await e.close();
      });
    }
  });

  testWidgets('a second tap on Flatten while it runs says nothing', (
    tester,
  ) async {
    final e = await _Editor.mount(
      tester,
      twoPhotos,
      newPhoto: newPhoto,
      at: _Step.storeBytes,
    );
    await flatten(e);
    await e.untilHeld();
    await flatten(e);
    e.letGo();
    final rounds = await e.until(
      () => e.toasts.isNotEmpty,
      'the merge to land',
    );
    await e.rounds(rounds + 10);
    expect(e.toasts, [en.flattenedLayers(2)]);
    expect(e.open.currentFrame.layers, hasLength(1));
    await e.close();
  });

  // A stroke has no cover and is short, so they wait for it (#115).
  group('behind a stroke that is still being written,', () {
    Future<void> firstStroke(_Editor e) async {
      await erase(e, y: 0.3);
      await e.until(() => e.mask != null, 'the first stroke to land');
    }

    Future<void> secondStrokeHeld(_Editor e) async {
      await erase(e, y: 0.7);
      await e.untilHeld();
    }

    testWidgets('Undo takes back that stroke only, and Redo brings it back', (
      tester,
    ) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.maskSave,
        skip: 1,
      );
      await firstStroke(e);
      final first = e.mask;
      await secondStrokeHeld(e);
      await e.tap(_undo);
      expect(e.mask, first, reason: 'its turn has not come');

      e.letGo();
      final rounds = await e.until(() => e.canRedo, 'the undo to follow');
      await e.rounds(rounds + 10);
      expect(e.masks.saved, hasLength(2));
      expect(e.mask, first);

      await e.tap(_redo);
      expect(e.mask, e.masks.saved.last);
      final mask = await e.readMask();
      expect(mask.rowMin(0.3), lessThan(16), reason: 'the first stroke');
      expect(mask.rowMin(0.7), lessThan(16), reason: 'the second stroke');
      expect(e.toasts, isEmpty);
      await e.close();
    });

    testWidgets('Redo has nothing left to bring back', (tester) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.maskSave,
        skip: 1,
      );
      await firstStroke(e);
      await e.tap(_undo);
      expect(e.mask, isNull);
      await secondStrokeHeld(e);
      await e.tap(_redo);

      e.letGo();
      final rounds = await e.until(
        () => e.masks.saved.length == 2,
        'the second stroke to be saved',
      );
      await e.rounds(rounds + 10);
      expect(e.mask, e.masks.saved.last);
      expect(e.canRedo, isFalse);
      final mask = await e.readMask();
      expect(mask.rowMin(0.7), lessThan(16), reason: 'the second stroke');
      expect(mask.rowMin(0.3), 255, reason: 'the undone stroke');
      await e.close();
    });

    testWidgets('Undo leaves a project that was opened meanwhile alone', (
      tester,
    ) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.maskSave,
      );
      e.controller.rename('Alpha 1');
      await tester.pump();
      await erase(e);
      await e.untilHeld();
      await e.tap(_undo);

      e.controller.loadProject(beta());
      e.controller.addTextLayer();
      await tester.pump();
      final left = e.open;
      expect(left.currentFrame.layers, hasLength(2));
      e.letGo();
      await e.until(() => e.masks.saved.isNotEmpty, 'the stroke to be saved');
      await e.rounds(10);
      expect(e.open, left);
      await e.close();
    });
  });

  // Work that ends badly under a sheet the user is still looking at (#106).
  group('the sheet that is still open:', () {
    final spinner = find.text(en.engineWorking(engineName));
    final feather = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(Slider),
    );

    Future<void> runToDone(_Editor e) async {
      await runSheet(e);
      await e.until(() => feather.evaluate().isNotEmpty, 'the done stage');
    }

    /// Waits for what is said and lets whatever follows it happen.
    Future<void> settle(_Editor e) async {
      final rounds = await e.until(() => e.toasts.isNotEmpty, 'a toast');
      await e.rounds(rounds + 10);
    }

    /// One toast about the deleted layer, no sheet, and still the editor.
    Future<void> expectSheetClosed(_Editor e) async {
      await settle(e);
      // A popped editor takes a transition of its own to go.
      await e.tester.pump(const Duration(seconds: 1));
      expect(e.toasts, [en.layerGoneCutoutDiscarded]);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.byType(EditorScreen), findsOneWidget);
      expect(spinner, findsNothing);
    }

    for (final (name, at, failure) in <(String, _Step, Object)>[
      ('the mask cannot be saved', _Step.maskSave, broken),
      ('the engine fails', _Step.cutOut, StateError('held')),
    ]) {
      testWidgets('offers the cut-out again when $name', (tester) async {
        final e = await _Editor.mount(
          tester,
          alpha,
          newPhoto: newPhoto,
          at: at,
          failure: failure,
        );
        await runSheet(e);
        await e.untilHeld();
        expect(spinner, findsOneWidget);
        e.letGo();
        await settle(e);
        expect(e.toasts, [en.bgRemovalFailed]);
        expect(spinner, findsNothing);
        expect(
          find.widgetWithText(FilledButton, en.removeBackground),
          findsOneWidget,
        );
        await e.close();
      });
    }

    testWidgets('closes when its photo is deleted while the engine runs', (
      tester,
    ) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.cutOut,
      );
      await runSheet(e);
      await e.untilHeld();
      e.controller.removeLayer('l_1');
      e.letGo();
      await expectSheetClosed(e);
      await e.close();
    });

    testWidgets('is not popped again while it is already on its way out', (
      tester,
    ) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.maskSave,
      );
      await runSheet(e);
      await e.untilHeld();
      e.controller.removeLayer('l_1');
      await tester.tapAt(const Offset(200, 20)); // the scrim
      await tester.pump();
      // Dismissed but still mounted: a pop now would take the editor.
      final sheet = find.byType(BottomSheet);
      expect(sheet, findsOneWidget);
      expect(ModalRoute.of(tester.element(sheet))!.isCurrent, isFalse);
      e.letGo();
      await expectSheetClosed(e);
      await e.close();
    });

    testWidgets('stays on done when the save after a feather change fails', (
      tester,
    ) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.maskSave,
        skip: 1,
        failure: broken,
      );
      await runToDone(e);
      final first = e.mask;
      expect(first, isNotNull);
      await e.tap(feather);
      await e.untilHeld();
      e.letGo();
      await settle(e);
      expect(e.toasts, [en.bgRemovalFailed]);
      expect(feather, findsOneWidget);
      expect(e.mask, first);
      expect(spinner, findsNothing);
      await e.close();
    });

    testWidgets('closes when its photo is deleted before a feather change', (
      tester,
    ) async {
      final e = await _Editor.mount(tester, alpha, newPhoto: newPhoto);
      await runToDone(e);
      e.controller.removeLayer('l_1');
      await e.tester.pump();
      await e.tap(feather);
      await expectSheetClosed(e);
      await e.close();
    });

    testWidgets('a feather save that fails once another project is open says '
        'nothing', (tester) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.maskSave,
        skip: 1,
        failure: broken,
      );
      await runToDone(e);
      await e.tap(feather);
      await e.untilHeld();
      await e.tap(find.widgetWithText(FilledButton, en.applyToLayer));
      expect(find.byType(BottomSheet), findsNothing);
      final other = beta();
      e.controller.loadProject(other);
      await tester.pump();
      e.letGo();
      await e.rounds(10);
      expect(e.toasts, isEmpty);
      expect(e.open, other);
      expect(spinner, findsNothing);
      await tester.pump(_pastSaveDelay);
      expect(e.savedIds, isNot(contains('beta')));
      await e.close();
    });

    // The brush is ready as soon as the sheet is gone, and a stroke made then
    // would be painted on the mask the feather change is about to replace.
    testWidgets('covers the canvas once closed over a feather change, so no '
        'stroke is lost under it (#111)', (tester) async {
      final e = await _Editor.mount(
        tester,
        alpha,
        newPhoto: newPhoto,
        at: _Step.maskSave,
        skip: 1,
      );
      final overlay = find.text(en.removingBackground);
      await runToDone(e);
      await askHeld(e, () => e.tap(feather));
      expect(overlay, findsNothing, reason: 'the sheet shows its own work');

      // One frame only: the sheet is still sliding out, and its scrim lets taps
      // through already.
      await tester.tap(find.widgetWithText(FilledButton, en.applyToLayer));
      await tester.pump();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(overlay, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 400));

      e.controller
        ..setTool(EditorTool.cutout)
        ..selectLayer('l_1');
      await tester.pump();
      final button = find.widgetWithText(GradientButton, en.working);
      expect(tester.widget<GradientButton>(button).busy, isTrue);

      await erase(e, y: 0.3);
      e.letGo();
      await e.until(() => overlay.evaluate().isEmpty, 'the canvas to be free');
      await erase(e, y: 0.7);
      await e.until(
        () => e.masks.saved.length == 3 && e.mask == e.masks.saved.last,
        'the second stroke to land',
      );

      final mask = await tester.runAsync(() => e.masks.load(e.mask!));
      // In the row nearest to the stroke, which is narrow, and well inside what
      // the cut-out keeps: further right it is empty anyway.
      int rowMin(double y) => [
        for (var x = 8; x < 32; x++) mask!.at(x, (y * 64).round()),
      ].reduce((a, b) => a < b ? a : b);
      expect(rowMin(0.7), lessThan(16), reason: 'the stroke after the work');
      expect(rowMin(0.3), 255, reason: 'the stroke tried under the overlay');
      await e.close();
    });

    // Cut-outs of one photo are not ready in the order they were asked for, and
    // the one asked for last stays (#108). "First" and "second" are in the
    // order of asking.
    group('with two cut-outs asked for:', () {
      /// The sheet is still there, on done. A popped one stays mounted while it
      /// slides out, so that has to have had its time.
      Future<void> expectOnDone(_Editor e) async {
        await e.tester.pump(const Duration(seconds: 1));
        expect(feather, findsOneWidget);
        expect(spinner, findsNothing);
      }

      /// [mask] is on the photo, nothing was said and the sheet is on done.
      Future<void> expectKept(_Editor e, String? mask) async {
        expect(e.mask, mask);
        expect(e.toasts, isEmpty);
        await expectOnDone(e);
      }

      /// The sheet on done, with the mask of every feather change held.
      Future<_Editor> twoFeathersHeld(WidgetTester tester) async {
        final e = await _Editor.mount(
          tester,
          alpha,
          newPhoto: newPhoto,
          at: _Step.maskSave,
          skip: 1,
        );
        await runToDone(e);
        await askHeld(e, () => e.tap(feather));
        await askHeld(e, () => e.tap(feather));
        return e;
      }

      /// Lets the first go once the second is on the photo, and waits for its
      /// mask to be saved too.
      Future<void> firstReadyLast(_Editor e) async {
        final rounds = await land(e, e.gate.held[1]);
        final second = e.mask;
        e.gate.held[0].complete();
        await e.until(() => e.masks.saved.length == 3, 'the first to be saved');
        await e.rounds(rounds + 10);
        await expectKept(e, second);
      }

      testWidgets('the second feather change stays', (tester) async {
        final e = await twoFeathersHeld(tester);
        await firstReadyLast(e);
        await e.close();
      });

      testWidgets('a new run stays over the feather change before it', (
        tester,
      ) async {
        final e = await _Editor.mount(
          tester,
          alpha,
          newPhoto: newPhoto,
          at: _Step.maskSave,
          skip: 1,
        );
        await runToDone(e);
        await askHeld(e, () => e.tap(feather));
        await askHeld(e, () async {
          await e.tap(
            find.descendant(
              of: find.byType(BottomSheet),
              matching: find.byIcon(Icons.refresh),
            ),
          );
          await e.tap(find.widgetWithText(FilledButton, en.removeBackground));
        });
        await firstReadyLast(e);
        await e.close();
      });

      testWidgets('the first lands when the second fails', (tester) async {
        final e = await twoFeathersHeld(tester);
        e.gate.held[1].completeError(StateError('held'));
        await settle(e);
        await land(e, e.gate.held[0]);
        expect(e.toasts, [en.bgRemovalFailed]);
        await expectOnDone(e);
        await e.close();
      });

      testWidgets('the first says nothing when it fails after the second', (
        tester,
      ) async {
        final e = await twoFeathersHeld(tester);
        final rounds = await land(e, e.gate.held[1]);
        final second = e.mask;
        e.gate.held[0].completeError(broken);
        await e.rounds(2 * rounds + 10);
        await expectKept(e, second);
        await e.close();
      });

      for (final (first, ask) in <(String, Future<void> Function(_Editor))>[
        ('a dismissed sheet', cutOutFromSheet),
        ('the panel', cutOutFromPanel),
      ]) {
        for (final (name, failure) in <(String, Object?)>[
          ('lands', null),
          ('fails', broken),
          ('finds no engine', noEngine),
        ]) {
          testWidgets('a run of $first that $name after the next sheet\'s run '
              'changes nothing', (tester) async {
            final e = await _Editor.mount(
              tester,
              alpha,
              newPhoto: newPhoto,
              at: _Step.cutOut,
            );
            await askHeld(e, () => ask(e));
            await askHeld(e, () => runSheet(e));
            final rounds = await land(e, e.gate.held[1]);
            final second = e.mask;
            failure == null
                ? e.gate.held[0].complete()
                : e.gate.held[0].completeError(failure);
            await e.rounds(2 * rounds + 10);
            await expectKept(e, second);
            await e.close();
          });
        }
      }

      // The engine's answer is not the last thing waited for: the mask is saved
      // after it, and a newer cut-out can land meanwhile.
      testWidgets('a run of the panel whose mask is saved after the next '
          'sheet\'s run changes nothing', (tester) async {
        final e = await _Editor.mount(
          tester,
          alpha,
          newPhoto: newPhoto,
          at: _Step.maskSave,
        );
        await askHeld(e, () => cutOutFromPanel(e));
        await askHeld(e, () => runSheet(e));
        final rounds = await land(e, e.gate.held[1]);
        final second = e.mask;
        e.gate.held[0].complete();
        await e.until(() => e.masks.saved.length == 2, 'the first to be saved');
        await e.rounds(rounds + 10);
        await expectKept(e, second);
        await e.close();
      });

      testWidgets('on two photos both land', (tester) async {
        final e = await _Editor.mount(
          tester,
          (_) =>
              project('alpha', [photo(alphaPhoto), photo(newPhoto, id: 'l_2')]),
          newPhoto: newPhoto,
          at: _Step.maskSave,
          skip: 1,
        );
        await runToDone(e);
        await askHeld(e, () => e.tap(feather));
        await e.tap(find.widgetWithText(FilledButton, en.applyToLayer));
        await askHeld(e, () => runSheet(e, id: 'l_2'));
        await land(e, e.gate.held[1], id: 'l_2');
        final other = e.maskOf('l_2');
        await land(e, e.gate.held[0]);
        expect(e.maskOf('l_2'), other);
        expect(e.toasts, isEmpty);
        await expectOnDone(e);
        await e.close();
      });

      testWidgets('a mask that was replaced is deleted once undo cannot '
          'reach it', (tester) async {
        final e = await _Editor.mount(tester, alpha, newPhoto: newPhoto);
        await runToDone(e);
        for (final saved in [2, 3]) {
          await e.tap(feather);
          await e.until(
            () => e.masks.saved.length == saved && e.mask == e.masks.saved.last,
            'the feather change to land',
          );
        }
        // More edits than the undo history keeps.
        for (var i = 0; i < 60; i++) {
          e.controller.rename('Alpha $i');
        }
        await e.rounds(10);
        expect(
          [for (final path in e.masks.saved) File(path).existsSync()],
          [false, false, true],
        );
        await tester.pump(_pastSaveDelay);
        await e.close();
      });
    });
  });

  // The AI Cut sheet can be closed over its engine, and the cut-out goes on:
  // Resize image waits for it as it does for the panel's (#111).
  group('Resize image waits for a cut-out', () {
    for (final (name, cutOut) in <(String, Future<void> Function(_Editor))>[
      ('from the panel', (e) => askHeld(e, () => cutOutFromPanel(e))),
      ('from a dismissed sheet', cutOutFromSheet),
      (
        'from a dismissed sheet, with a newer one on the photo',
        (e) async {
          await cutOutFromSheet(e);
          await askHeld(e, () => cutOutFromSheet(e));
          await land(e, e.gate.held[1]);
        },
      ),
    ]) {
      testWidgets(name, (tester) async {
        // Nothing says that a resize is waiting, so it is given twice as long
        // as one takes by itself.
        var e = await _Editor.mount(tester, alpha, newPhoto: newPhoto);
        await resize(e);
        final rounds = await e.until(
          () => e.open.canvasWidth == 540,
          'a resize with nothing in its way',
        );
        await e.close();

        e = await _Editor.mount(
          tester,
          alpha,
          newPhoto: newPhoto,
          at: _Step.cutOut,
        );
        await cutOut(e);
        expect(find.text(en.removingBackground), findsOneWidget);
        await resize(e);
        await e.rounds(2 * rounds + 10);
        expect(
          e.open.canvasWidth,
          1080,
          reason: 'the cut-out is still running',
        );

        e.letGo();
        await e.until(() => e.toasts.length == 2, 'the resize to follow');
        expect(e.toasts, [
          en.backgroundRemovedWith(engineName),
          en.imageResizedTo(540, 540),
        ]);
        expect(e.open.canvasWidth, 540);
        final layer = e.open.currentFrame.layers.single as ImageLayer;
        final (photoSize, mask) = (await tester.runAsync(
          () async => (
            await MaskStore.decodeImageSize(layer.assetPath),
            await e.masks.load(layer.maskPath!),
          ),
        ))!;
        expect(Size(mask.width.toDouble(), mask.height.toDouble()), photoSize);
        expect(photoSize, isNot(const Size(64, 64)));
        await e.close();
      });
    }
  });

  // A cut-out asked for now would be made from pixels that are on their way
  // out, or be undone by a removal that puts back the mask it started from
  // (#111).
  group('no cut-out starts while', () {
    for (final (name, at, from, ask, busy, button)
        in <
          (
            String,
            _Step,
            Project Function(Directory),
            Future<void> Function(_Editor),
            String,
            String,
          )
        >[
          (
            'a photo is resized',
            _Step.resample,
            alpha,
            resize,
            en.resizingImage,
            en.removeBackground,
          ),
          (
            'an object is erased',
            _Step.segmentAt,
            alpha,
            (e) => removeObject(e, fill: false),
            en.findingObject,
            en.removeBackground,
          ),
          (
            'an object is filled',
            _Step.fill,
            cutOutAlpha,
            (e) => removeObject(e, fill: true),
            en.fillingBackground,
            en.undoRemoval,
          ),
          (
            'layers are merged',
            _Step.storeBytes,
            twoPhotos,
            flatten,
            en.mergingLayers,
            en.removeBackground,
          ),
        ]) {
      testWidgets(name, (tester) async {
        final e = await _Editor.mount(tester, from, newPhoto: newPhoto, at: at);
        await ask(e);
        await e.untilHeld();

        e.controller.selectLayer('l_1');
        await tester.pump();
        await e.tap(find.text(en.aiCut));
        expect(find.byType(BottomSheet), findsNothing);

        // The panel's button. Remove object left the panel on its own tab.
        e.controller.setTool(EditorTool.cutout);
        await tester.pump();
        if (at == _Step.segmentAt || at == _Step.fill) {
          await e.tap(find.text(en.background));
        }
        await e.tap(find.text(button));
        expect(find.text(en.removingBackground), findsNothing);
        expect(e.toasts, [busy]);
        expect(e.open, e.loaded);

        e.letGo();
        await e.until(() => e.open != e.loaded, 'the work to land');
        await e.tap(find.text(en.aiCut));
        expect(find.byType(BottomSheet), findsOneWidget);
        await e.close();
      });
    }
  });
}

/// Past the 800 ms autosave debounce.
const _pastSaveDelay = Duration(seconds: 1);

/// The top bar's buttons.
final _undo = find.widgetWithIcon(IconButton, Icons.undo);
final _redo = find.widgetWithIcon(IconButton, Icons.redo);

extension on AlphaMask {
  /// The least alpha in the row nearest to [y] of the height: a stroke is only
  /// about three pixels wide.
  int rowMin(double y) => [
    for (var x = 0; x < width; x++) at(x, (y * height).round()),
  ].reduce((a, b) => a < b ? a : b);
}

/// The left of the photo kept and a small blob of clutter on its right, with
/// nothing between them: a tap on the blob is a removal that needs no model.
AlphaMask _twoBlobs() {
  final mask = AlphaMask.empty(64, 64);
  for (var y = 0; y < 64; y++) {
    for (var x = 0; x < 64; x++) {
      final clutter = x >= 50 && x < 60 && y >= 22 && y < 42;
      if (x < 40 || clutter) mask.alpha[y * 64 + x] = 255;
    }
  }
  return mask;
}

/// Where a piece of work can be held.
enum _Step {
  maskSave,
  cutOut,
  segmentAt,
  fill,
  storeBytes,
  resample,
  pick,
  paste,
}

/// Holds the work that reaches [at] until [open] or its own entry in [held]
/// is completed, and then ends it with [failure] if there is one.
class _Gate {
  _Gate(this.at, this.failure, {this.skip = 0});

  final _Step? at;
  final Object? failure;

  /// Passes of [at] that still go through before one is held.
  int skip;
  final Completer<void> open = Completer();
  bool reached = false;

  /// The passes held so far, in the order they came. One can be let go, or
  /// failed, on its own.
  final List<Completer<void>> held = [];

  /// A step that fails at once, on the way to [at].
  _Step? broken;

  Future<void> pass(_Step step) async {
    if (step == broken) throw const FileSystemException('broken');
    if (step != at) return;
    if (skip > 0) {
      skip--;
      return;
    }
    reached = true;
    final own = Completer<void>();
    held.add(own);
    await Future.any([open.future, own.future]);
    if (failure case final error?) throw error;
  }
}

/// A mounted [EditorScreen] on one project, with every slow collaborator
/// behind a [_Gate].
class _Editor {
  _Editor._(this.tester, this.container, this.loaded, this.gate, this.masks);

  final WidgetTester tester;
  final ProviderContainer container;

  /// The project it was opened on, as it was then.
  final Project loaded;
  final _Gate gate;
  final _Masks masks;

  /// Every toast so far. Read from what is announced to a screen reader, since
  /// the pill itself may come and go between two looks at the tree.
  final List<String> toasts = [];

  static Future<_Editor> mount(
    WidgetTester tester,
    Project Function(Directory dir) project, {
    required String newPhoto,
    _Step? at,
    Object? failure,
    int skip = 0,
  }) async {
    setSurface(tester, const Size(412, 915));
    ProjectCanvas.existsCache.clear();
    final dir = Directory.systemTemp.createTempSync('chromis_late_editor');
    addTearDown(() => dir.deleteSync(recursive: true));
    final gate = _Gate(at, failure, skip: skip);
    final masks = _Masks(gate, dir);
    final imports = _Imports(gate, dir, newPhoto);
    final container = ProviderContainer(
      overrides: [
        isProProvider.overrideWithValue(true),
        projectRepositoryProvider.overrideWithValue(_RecordingRepo()),
        settingsStoreProvider.overrideWithValue(SettingsStore(baseDir: dir)),
        maskStoreProvider.overrideWithValue(masks),
        imageImportServiceProvider.overrideWithValue(imports),
        photoResamplerProvider.overrideWithValue(
          _Resampler(gate, imports: imports, masks: masks),
        ),
        segmentationRegistryProvider.overrideWithValue(
          SegmentationRegistry([_CutOutEngine(gate)]),
        ),
        aiCapabilityProvider.overrideWith(
          (ref) async => (samAllowed: true, reason: null),
        ),
        objectSegmentationEngineProvider.overrideWithValue(_ObjectEngine(gate)),
        // Chosen already, so the first fill does not ask, and the tier that
        // needs no model.
        fillQualityProvider.overrideWith(_LowMemoryFill.new),
        contentFillEngineProvider.overrideWithValue(
          _FillEngine(gate, File(newPhoto).readAsBytesSync()),
        ),
      ],
    );
    addTearDown(container.dispose);
    final loaded = project(dir);
    container.read(editorControllerProvider.notifier).loadProject(loaded);
    final editor = _Editor._(tester, container, loaded, gate, masks);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockDecodedMessageHandler<Object?>(
      SystemChannels.accessibility,
      (message) async {
        if (message case {
          'type': 'announce',
          'data': {'message': final String text},
        }) {
          editor.toasts.add(text);
        }
        return null;
      },
    );
    addTearDown(
      () => messenger.setMockDecodedMessageHandler<Object?>(
        SystemChannels.accessibility,
        null,
      ),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: darkAppTheme,
          home: const EditorScreen(),
        ),
      ),
    );
    await editor.rounds(5);
    return editor;
  }

  EditorController get controller =>
      container.read(editorControllerProvider.notifier);

  Project get open => container.read(editorControllerProvider).project;

  bool get canRedo => controller.canRedo;

  bool isLive(Finder button) =>
      tester.widget<IconButton>(button).onPressed != null;

  /// The mask of the open project's `l_1`.
  String? get mask => maskOf('l_1');

  /// The pixels of [mask].
  Future<AlphaMask> readMask() async =>
      (await tester.runAsync(() => masks.load(mask!)))!;

  String? maskOf(String id) => open.currentFrame.layers
      .whereType<ImageLayer>()
      .where((l) => l.id == id)
      .firstOrNull
      ?.maskPath;

  Set<String> get savedIds => {
    for (final p
        in (container.read(projectRepositoryProvider) as _RecordingRepo).saved)
      p.id,
  };

  /// The screen position of [logical], in the open project's canvas units.
  Offset onCanvas(Offset logical) {
    final canvas = tester.getRect(find.byType(EditorCanvas));
    return canvas.topLeft + logical * (canvas.width / open.canvasWidth);
  }

  /// The screen position [x], [y] (0 to 1) of the way across Alpha's photo:
  /// 880 of 1080 canvas units square, in the middle, whatever the canvas was
  /// resized to.
  Offset onPhoto(double x, double y) => onCanvas(
    (const Offset(100, 100) + Offset(x, y) * 880) * (open.canvasWidth / 1080),
  );

  Future<void> tap(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// [n] rounds of real time for what the fake clock cannot move - file I/O,
  /// image decoding, isolates - each with a frame for what follows from it.
  Future<void> rounds(int n) async {
    for (var i = 0; i < n; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  /// Waits for [condition] and answers how many rounds it took.
  Future<int> until(bool Function() condition, String what) async {
    for (var i = 0; i < 1000; i++) {
      if (condition()) return i;
      await rounds(1);
    }
    fail('waited in vain for $what; toasts: $toasts');
  }

  Future<void> untilHeld() =>
      until(() => gate.reached, 'the work to reach ${gate.at}');

  void letGo() => gate.open.complete();

  /// Takes the editor down while the test can still wait for its last save.
  Future<void> close() async {
    await tester.pumpWidget(const SizedBox());
    await rounds(5);
  }
}

class _Masks extends MaskStore {
  _Masks(this._gate, Directory dir) : super(baseDir: dir);

  final _Gate _gate;
  final List<String> saved = [];

  @override
  Future<String> save(AlphaMask mask, {String? id}) async {
    final path = await super.save(mask, id: id);
    await _gate.pass(_Step.maskSave);
    saved.add(path);
    return path;
  }
}

class _Imports extends ImageImportService {
  _Imports(this._gate, this._dir, this._photo);

  final _Gate _gate;
  final Directory _dir;
  final String _photo;
  int _stored = 0;

  @override
  Future<String?> pickFromGallery() async {
    await _gate.pass(_Step.pick);
    return _photo;
  }

  @override
  Future<String?> pasteFromClipboard() async {
    await _gate.pass(_Step.paste);
    return _photo;
  }

  @override
  Future<String> storeBytes(Uint8List bytes, {String ext = 'png'}) async {
    final file = File('${_dir.path}/img_${_stored++}.$ext');
    await file.writeAsBytes(bytes);
    await _gate.pass(_Step.storeBytes);
    return file.path;
  }
}

class _Resampler extends PhotoResampler {
  _Resampler(this._gate, {required super.imports, required super.masks});

  final _Gate _gate;

  @override
  Future<Map<String, ResampledPhoto>> resample(
    Project project, {
    required int width,
    required int height,
    required ResampleMethod method,
  }) async {
    final photos = await super.resample(
      project,
      width: width,
      height: height,
      method: method,
    );
    await _gate.pass(_Step.resample);
    return photos;
  }
}

class _CutOutEngine implements SegmentationEngine {
  _CutOutEngine(this._gate);

  final _Gate _gate;

  @override
  String get id => SegModel.builtin.engineId;

  @override
  String get label => id;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<SegmentationResult> segment(SegmentationRequest request) async {
    await _gate.pass(_Step.cutOut);
    return SegmentationResult(mask: _twoBlobs(), engineId: id);
  }
}

/// Finds the middle rows of the photo, whatever is tapped.
class _ObjectEngine implements ObjectSegmentationEngine {
  _ObjectEngine(this._gate);

  final _Gate _gate;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<void> precompute(String imagePath) async {}

  @override
  Future<AlphaMask?> segmentAt(
    String imagePath,
    List<PromptPoint> points,
  ) async {
    await _gate.pass(_Step.segmentAt);
    final object = AlphaMask.empty(64, 64);
    object.alpha.fillRange(28 * 64, 36 * 64, 255);
    return object;
  }

  @override
  Future<void> dispose() async {}
}

class _FillEngine extends ContentFillEngine {
  _FillEngine(this._gate, this._filled);

  final _Gate _gate;
  final Uint8List _filled;

  @override
  Future<Uint8List?> fill(Uint8List imageBytes, AlphaMask region) async {
    await _gate.pass(_Step.fill);
    return _filled;
  }
}

class _LowMemoryFill extends FillQualityController {
  @override
  Future<FillQuality?> build() async => FillQuality.lowMemory;
}

/// Captures saves instead of touching the filesystem.
class _RecordingRepo implements ProjectRepository {
  final List<Project> saved = [];

  @override
  Future<void> save(Project project) async => saved.add(project);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
