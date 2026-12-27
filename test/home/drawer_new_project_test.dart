import 'dart:convert';
import 'dart:io';

import 'package:chromis/app/router.dart';
import 'package:chromis/core/models/frame.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/theme/app_theme.dart';
import 'package:chromis/features/editor/editor_screen.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/editor/state/editor_tool.dart';
import 'package:chromis/features/editor/widgets/editor_canvas.dart';
import 'package:chromis/features/editor/widgets/project_canvas.dart';
import 'package:chromis/features/go_pro/iap.dart';
import 'package:chromis/features/home/home_screen.dart';
import 'package:chromis/features/home/project_repository.dart';
import 'package:chromis/features/home/widgets/project_tile.dart';
import 'package:chromis/features/segmentation/alpha_mask.dart';
import 'package:chromis/features/segmentation/mask_store.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/surface.dart';
import '../support/test_disk.dart';

/// "New project" in the side menu, from Home and from the editor (#99).
///
/// The entry was dead: the drawer read its `ref` after it had closed, which
/// throws. From the editor there is more to get wrong, because an editor is
/// already mounted on the shared document when the new one is loaded. It must
/// not take the load for an edit, must not stay behind as a second editor, and
/// must not lose anything of the project it was showing.
///
/// Driven through the real router, since which editors are mounted is the
/// point.
void main() {
  /// Past the 800 ms autosave debounce.
  const pastSaveDelay = Duration(seconds: 1);

  /// Past the 5 s after which a failed autosave is tried again.
  const pastSaveRetry = Duration(seconds: 6);

  setUp(ProjectCanvas.existsCache.clear);

  /// Plays 1.2 s of animation, with real time in between for what the fake
  /// clock cannot move: file I/O, image decoding, isolates.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Settles until [done], for real files: how long those take is not ours.
  Future<void> settleUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await settle(tester);
    }
    expect(done(), isTrue, reason: 'still waiting');
    await settle(tester);
  }

  Future<ProviderContainer> pumpApp(
    WidgetTester tester,
    ProjectRepository repo, {
    MaskStore? masks,
  }) async {
    setSurface(tester, const Size(412, 915));
    final container = ProviderContainer(
      overrides: [
        projectRepositoryProvider.overrideWithValue(repo),
        isProProvider.overrideWithValue(true),
        if (masks != null) maskStoreProvider.overrideWithValue(masks),
      ],
    );
    addTearDown(container.dispose);
    final router = createAppRouter();
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          theme: darkAppTheme,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await settle(tester);
    return container;
  }

  Future<void> openFromHome(WidgetTester tester, String name) async {
    await tester.tap(find.widgetWithText(ProjectTile, name));
    await settle(tester);
    expect(find.byType(EditorScreen), findsOneWidget);
  }

  Future<void> newProjectFromMenu(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.menu));
    await settle(tester);
    // Inside the drawer: Home's own card behind it has the same label.
    await tester.tap(
      find.descendant(
        of: find.byType(Drawer),
        matching: find.text('New project'),
      ),
    );
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('size-sheet-confirm')));
    await settle(tester);
  }

  /// Takes the app down while the test can still wait for it: an editor that
  /// saved something refreshes Home's list on its way out.
  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  }

  Project openDocument(ProviderContainer container) =>
      container.read(editorControllerProvider).project;

  final isNewProject = startsWith('pe_');

  testWidgets('from Home it opens the editor on a new project', (tester) async {
    final repo = _RecordingRepo();
    final container = await pumpApp(tester, repo);

    await newProjectFromMenu(tester);

    expect(tester.takeException(), isNull);
    expect(find.byType(EditorScreen), findsOneWidget);
    expect(openDocument(container).id, isNewProject);

    await tester.pump(pastSaveDelay);
    expect(repo.saved, isEmpty, reason: 'an untouched blank is not saved');
  });

  testWidgets('from the editor it replaces that editor', (tester) async {
    final repo = _RecordingRepo([_project('a', 'Alpha')]);
    final container = await pumpApp(tester, repo);
    await openFromHome(tester, 'Alpha');
    expect(openDocument(container).id, 'a');

    await newProjectFromMenu(tester);

    expect(tester.takeException(), isNull);
    expect(openDocument(container).id, isNewProject);
    expect(
      find.byType(EditorScreen, skipOffstage: false),
      findsOneWidget,
      reason: 'a second editor would save the same document as well',
    );

    await tester.pump(pastSaveDelay);
    expect(repo.saved, isEmpty, reason: 'the load is not an edit');

    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byType(EditorScreen, skipOffstage: false), findsNothing);
  });

  testWidgets('an edit of the new project is saved once', (tester) async {
    final repo = _RecordingRepo([_project('a', 'Alpha')]);
    final container = await pumpApp(tester, repo);
    await openFromHome(tester, 'Alpha');
    await newProjectFromMenu(tester);

    container.read(editorControllerProvider.notifier).addTextLayer(text: 'new');
    await tester.pump(pastSaveDelay);

    expect(repo.saved.map((p) => [p.id, ..._texts(p)]), [
      [isNewProject, 'new'],
    ]);
    await closeApp(tester);
  });

  testWidgets('the last edit of the project left behind is still saved', (
    tester,
  ) async {
    // The disk is full, so the edit is still unsaved when the new project is
    // loaded. Without that there is nothing left to lose. It is the repository
    // that keeps it and tries again, so this one is real.
    final tmp = Directory.systemTemp.createTempSync('chromis_drawer');
    addTearDown(() => tmp.deleteSync(recursive: true));
    File('${tmp.path}/projects/a.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(_project('a', 'Alpha').toJson()));
    final disk = TestDisk()..full = true;
    final container = await pumpApp(
      tester,
      ProjectRepository(baseDir: tmp, writeFile: disk.write),
    );
    final controller = container.read(editorControllerProvider.notifier);
    final alpha = find.widgetWithText(ProjectTile, 'Alpha');
    await settleUntil(tester, () => alpha.evaluate().isNotEmpty);
    await tester.tap(alpha);
    await settleUntil(tester, () => openDocument(container).id == 'a');
    controller.addTextLayer(text: 'last');
    await tester.pump(pastSaveDelay);
    expect(tester.takeException(), isA<FileSystemException>());

    await newProjectFromMenu(tester);
    expect(tester.takeException(), isNull);
    expect(openDocument(container).id, isNewProject);
    // It waits beside an unsaved edit of the new project, not instead of it.
    controller.addTextLayer(text: 'new');
    await tester.pump(pastSaveDelay);
    expect(tester.takeException(), isA<FileSystemException>());
    expect(disk.landed, isEmpty);

    disk.full = false;
    await tester.pump(pastSaveRetry);
    await settleUntil(tester, () => disk.landed.length == 2);
    expect(
      disk.landed.map((p) => [p.id, ..._texts(p)]),
      unorderedEquals([
        ['a', 'last'],
        [isNewProject, 'new'],
      ]),
    );
    await closeApp(tester);
  });

  testWidgets('a mask the project left behind still uses is not deleted', (
    tester,
  ) async {
    final tmp = Directory.systemTemp.createTempSync('chromis_drawer');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final photo = File('${tmp.path}/img_1.png');
    final shared = File('${tmp.path}/mask_1.png');
    await tester.runAsync(() async {
      final png = await MaskStore.encodePng(AlphaMask.filled(64, 64, 255));
      photo.writeAsBytesSync(png);
      shared.writeAsBytesSync(png);
    });
    // What duplicating a cut-out photo leaves: two layers on one mask file.
    final repo = _RecordingRepo([
      _project('a', 'Alpha', [
        for (final id in ['l_1', 'l_2'])
          ImageLayer(
            id: id,
            name: id,
            assetPath: photo.path,
            maskPath: shared.path,
            transform: const LayerTransform(position: Offset(540, 540)),
          ),
      ]),
    ]);
    final container = await pumpApp(
      tester,
      repo,
      masks: MaskStore(baseDir: tmp),
    );
    await openFromHome(tester, 'Alpha');
    container.read(editorControllerProvider.notifier)
      ..setTool(EditorTool.erase)
      ..selectLayer('l_1');
    await settle(tester);

    await tester.drag(find.byType(EditorCanvas), const Offset(60, 0));
    String? maskOf(String id) => openDocument(container).currentFrame.layers
        .whereType<ImageLayer>()
        .firstWhere((l) => l.id == id)
        .maskPath;
    for (var i = 0; i < 10 && maskOf('l_1') == shared.path; i++) {
      await settle(tester);
    }
    expect(maskOf('l_1'), isNot(shared.path), reason: 'the stroke landed');
    expect(maskOf('l_2'), shared.path);

    await newProjectFromMenu(tester);
    expect(openDocument(container).id, isNewProject);
    await settle(tester);

    expect(shared.existsSync(), isTrue, reason: 'l_2 is still cut out by it');
    await closeApp(tester);
  });
}

Project _project(String id, String name, [List<Layer> layers = const []]) =>
    Project(
      id: id,
      name: name,
      canvasWidth: 1080,
      canvasHeight: 1080,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      frames: [Frame(id: '${id}_f0', layers: layers)],
    );

List<String> _texts(Project project) => [
  for (final layer in project.currentFrame.layers.whereType<TextLayer>())
    layer.text,
];

/// Captures saves instead of touching the filesystem, and lists the projects
/// it was given, so that Home has tiles to open.
class _RecordingRepo implements ProjectRepository {
  _RecordingRepo([this.projects = const []]);

  final List<Project> projects;
  final List<Project> saved = [];

  @override
  Future<void> save(Project project) async => saved.add(project);

  @override
  Future<Project?> load(String id) async =>
      projects.where((p) => p.id == id).firstOrNull;

  @override
  Future<List<Project>> list() async => projects;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
