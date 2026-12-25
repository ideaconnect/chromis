import 'package:chromis/core/models/frame.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/theme/app_theme.dart';
import 'package:chromis/features/editor/editor_screen.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/go_pro/iap.dart';
import 'package:chromis/features/grid/grid_templates.dart';
import 'package:chromis/features/home/project_repository.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/surface.dart';

/// A change to a collage's grid is a document edit, so the editor autosaves it.
///
/// Border width, corner radius and border color change nothing but
/// `Project.grid`, and on a collage without photos a new layout or photo count
/// rebuilds the frames with equal values. A "same document" check that leaves
/// the grid out drops each of them when it is the last thing the user does.
void main() {
  /// The autosave is debounced by 800 ms.
  const pastSaveDelay = Duration(seconds: 1);

  Project collage({int frames = 1}) => Project.empty(id: 'p').copyWith(
    grid: defaultGridSpec(2),
    frames: [for (var i = 0; i < frames; i++) Frame(id: 'p_f$i')],
  );

  /// The project is loaded before the editor mounts, so that the load is not
  /// itself seen as an edit.
  Future<
    ({
      ProviderContainer container,
      EditorController controller,
      _RecordingRepo repo,
    })
  >
  pumpEditor(WidgetTester tester, Project project) async {
    setSurface(tester, const Size(412, 915));
    final repo = _RecordingRepo();
    final container = ProviderContainer(
      overrides: [
        isProProvider.overrideWithValue(true),
        projectRepositoryProvider.overrideWithValue(repo),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(editorControllerProvider.notifier);
    controller.loadProject(project);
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
    await tester.pump(pastSaveDelay);
    expect(repo.saved, isEmpty, reason: 'opening a project is not an edit');
    return (container: container, controller: controller, repo: repo);
  }

  testWidgets('a new border width is saved', (tester) async {
    final (container: _, :controller, :repo) = await pumpEditor(
      tester,
      collage(),
    );

    controller.setGridBorder(width: 30);
    await tester.pump(pastSaveDelay);

    expect(repo.saved.map((p) => p.grid?.borderWidth), [30]);
    expect(repo.saved.single.grid?.outerMargin, 30);
  });

  testWidgets('a new corner radius is saved', (tester) async {
    final (container: _, :controller, :repo) = await pumpEditor(
      tester,
      collage(),
    );

    controller.setGridBorder(radius: 24);
    await tester.pump(pastSaveDelay);

    expect(repo.saved.map((p) => p.grid?.cornerRadius), [24]);
  });

  testWidgets('a new border color is saved', (tester) async {
    final (container: _, :controller, :repo) = await pumpEditor(
      tester,
      collage(),
    );

    controller.setGridBorder(color: const Color(0xFF112233));
    await tester.pump(pastSaveDelay);

    expect(repo.saved.map((p) => p.grid?.borderColor), [
      const Color(0xFF112233),
    ]);
  });

  testWidgets('a new photo count on an empty collage is saved', (tester) async {
    final (container: _, :controller, :repo) = await pumpEditor(
      tester,
      collage(),
    );

    controller.setGridPhotoCount(3);
    await tester.pump(pastSaveDelay);

    expect(repo.saved.map((p) => p.grid?.cellCount), [3]);
  });

  testWidgets('undo and redo of a grid change are saved', (tester) async {
    final project = collage();
    final original = project.grid!;
    final wide = original.copyWith(borderWidth: 30, outerMargin: 30);
    final (container: _, :controller, :repo) = await pumpEditor(
      tester,
      project,
    );

    controller.setGridBorder(width: 30);
    await tester.pump(pastSaveDelay);
    controller.undo();
    await tester.pump(pastSaveDelay);
    controller.redo();
    await tester.pump(pastSaveDelay);

    expect(repo.saved.map((p) => p.grid), [wide, original, wide]);
  });

  testWidgets('switching frames saves nothing', (tester) async {
    final (:container, :controller, :repo) = await pumpEditor(
      tester,
      collage(frames: 2),
    );

    controller.selectFrame(1);
    await tester.pump(pastSaveDelay);

    expect(
      container.read(editorControllerProvider).project.currentFrameIndex,
      1,
    );
    expect(repo.saved, isEmpty);
  });
}

/// Captures saves instead of touching the filesystem.
class _RecordingRepo implements ProjectRepository {
  final List<Project> saved = [];

  @override
  Future<void> save(Project project) async => saved.add(project);

  @override
  Future<List<Project>> list() async => saved;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
