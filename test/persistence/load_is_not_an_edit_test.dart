import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/theme/app_theme.dart';
import 'package:chromis/features/editor/editor_screen.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/go_pro/iap.dart';
import 'package:chromis/features/home/project_repository.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/surface.dart';

/// Loading a project into a mounted editor is not an edit of it (#99).
///
/// The editor autosaves whatever document change it hears, and the document is
/// shared: the menu loads another project while an editor is still on screen or
/// covered. Taken for an edit, that load wrote an untouched blank project to
/// disk, and replaced the previous project's snapshot still waiting for its
/// save.
void main() {
  /// Past the 800 ms autosave debounce.
  const pastSaveDelay = Duration(seconds: 1);

  Project project(String id) =>
      Project.empty(id: id, createdAt: DateTime(2026));

  /// An editor mounted on project `a`.
  Future<(EditorController, _RecordingRepo)> pumpEditor(
    WidgetTester tester,
  ) async {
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
    controller.loadProject(project('a'));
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
    expect(repo.saved, isEmpty);
    return (controller, repo);
  }

  testWidgets('loading another project saves nothing, the next edit is saved', (
    tester,
  ) async {
    final (controller, repo) = await pumpEditor(tester);

    controller.loadProject(project('b'));
    await tester.pump(pastSaveDelay);
    expect(repo.saved, isEmpty);

    controller.addTextLayer();
    await tester.pump(pastSaveDelay);
    expect(repo.saved.map((p) => (p.id, p.currentFrame.layers.length)), [
      ('b', 1),
    ]);
  });

  testWidgets('an edit after loading a project equal to the open one is saved', (
    tester,
  ) async {
    final (controller, repo) = await pumpEditor(tester);
    expect(project('a'), project('a'), reason: 'equal, not identical');

    // Nothing in the document changes here, so an editor that counted loads by
    // the notifications it gets would still be waiting for this one and take
    // the edit below for it.
    controller.loadProject(project('a'));
    await tester.pump(pastSaveDelay);
    expect(repo.saved, isEmpty);

    controller.addTextLayer();
    await tester.pump(pastSaveDelay);
    expect(repo.saved.map((p) => (p.id, p.currentFrame.layers.length)), [
      ('a', 1),
    ]);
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
