import 'dart:async';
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
import 'package:chromis/features/editor/widgets/project_canvas.dart';
import 'package:chromis/features/go_pro/iap.dart';
import 'package:chromis/features/home/all_projects_screen.dart';
import 'package:chromis/features/home/home_screen.dart';
import 'package:chromis/features/home/project_repository.dart';
import 'package:chromis/features/home/widgets/project_tile.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/surface.dart';

/// Leaving the editor and opening a project again right away (#98).
///
/// Home and All projects list projects from memory, and that list is refreshed
/// only when an editor is disposed. Opening the listed copy showed the project
/// as it was before the session, and the next autosave wrote it over the
/// session's work.
///
/// Driven through the real router and a real [ProjectRepository], since the
/// order of the transition, the last write and the read is the point. Fake time
/// (`pump`) and real I/O ([io]) are moved separately: a write that was started
/// stays in flight until the test calls [io].
void main() {
  /// The autosave debounce.
  const saveDelay = Duration(milliseconds: 800);

  /// Past it.
  const pastSaveDelay = Duration(seconds: 1);

  late Directory tmp;
  late _HoldingRepo repo;

  setUp(() {
    ProjectCanvas.existsCache.clear();
    tmp = Directory.systemTemp.createTempSync('chromis_reopen');
    repo = _HoldingRepo(tmp);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// Lets the repository finish everything the test does not hold. No fake time
  /// passes: no timer fires and no transition moves on.
  Future<void> io(WidgetTester tester) async {
    await tester.pump();
    // A save is flushed to the device, which takes seconds on a busy disk.
    final waited = Stopwatch()..start();
    while (repo.working > 0) {
      expect(waited.elapsed.inSeconds, lessThan(60), reason: 'a call hangs');
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump();
    }
  }

  /// Plays 1.2 s: past every transition, and past the autosave debounce.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await io(tester);
      await tester.pump(const Duration(milliseconds: 100));
    }
    await io(tester);
  }

  /// The app on Home, with "Alpha" on disk: one text layer, "one".
  Future<ProviderContainer> pumpApp(WidgetTester tester) async {
    File('${tmp.path}/projects/a.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(_alpha().toJson()));
    setSurface(tester, const Size(412, 915));
    final container = ProviderContainer(
      overrides: [
        projectRepositoryProvider.overrideWithValue(repo),
        isProProvider.overrideWithValue(true),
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

  /// Takes the app down while the test can still wait for it: an editor that
  /// saved something refreshes Home's list on its way out.
  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  }

  Finder tileOn(Type screen) => find.descendant(
    of: find.byType(screen),
    matching: find.widgetWithText(ProjectTile, 'Alpha'),
  );

  /// Every mounted editor, also a covered one.
  final editors = find.byType(EditorScreen, skipOffstage: false);

  /// Taps the tile and waits for the project, but plays no transition. The
  /// check is on the load: the document alone cannot tell a project that was
  /// opened again from one that never left.
  Future<void> tapTile(
    WidgetTester tester,
    ProviderContainer container,
    Type screen,
  ) async {
    final before = container.read(editorControllerProvider).loadId;
    await tester.tap(tileOn(screen));
    await io(tester);
    expect(
      container.read(editorControllerProvider).loadId,
      before + 1,
      reason: 'the tap on the tile opened the project',
    );
  }

  Future<void> tapMenuEntry(WidgetTester tester, String label) async {
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250)); // the drawer slides
    // Inside the drawer: Home's own card behind it has the same label.
    await tester.tap(
      find.descendant(of: find.byType(Drawer), matching: find.text(label)),
    );
    await tester.pump();
  }

  /// All projects is on screen, with nothing but Home under it.
  Future<void> expectListRightOverHome(WidgetTester tester) async {
    expect(find.byType(AllProjectsScreen), findsOneWidget);
    expect(
      editors,
      findsNothing,
      reason:
          'it would save the project that All projects opens, renames or '
          'deletes',
    );
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byType(AllProjectsScreen, skipOffstage: false), findsNothing);
  }

  EditorController controllerOf(ProviderContainer container) =>
      container.read(editorControllerProvider.notifier);

  List<String> shown(ProviderContainer container) =>
      _texts(container.read(editorControllerProvider).project);

  Project onDisk(String id) => Project.fromJson(
    (jsonDecode(File('${tmp.path}/projects/$id.json').readAsStringSync())
            as Map)
        .cast<String, dynamic>(),
  );

  /// Opens Alpha from its Home tile and adds "two", which is autosaved.
  Future<ProviderContainer> pumpSession(WidgetTester tester) async {
    final container = await pumpApp(tester);
    await tapTile(tester, container, HomeScreen);
    await settle(tester);
    expect(find.byType(EditorScreen), findsOneWidget);
    controllerOf(container).addTextLayer(text: 'two');
    await tester.pump(pastSaveDelay);
    await io(tester);
    expect(_texts(onDisk('a')), ['one', 'two']);
    return container;
  }

  group('the menu, then All projects', () {
    testWidgets('the open project comes back with the session in it', (
      tester,
    ) async {
      final container = await pumpSession(tester);

      await tapMenuEntry(tester, 'All projects');
      await settle(tester);
      await tapTile(tester, container, AllProjectsScreen);
      await settle(tester);
      expect(find.byType(EditorScreen), findsOneWidget);
      expect(shown(container), ['one', 'two']);

      controllerOf(container).addTextLayer(text: 'three');
      await tester.pump(pastSaveDelay);
      await io(tester);
      expect(tester.takeException(), isNull);
      expect(_texts(onDisk('a')), ['one', 'two', 'three']);
      await closeApp(tester);
    });

    for (final rounds in [1, 2]) {
      testWidgets('no editor stays behind, and one Back is Home '
          '(round $rounds)', (tester) async {
        final container = await pumpSession(tester);

        await tapMenuEntry(tester, 'All projects');
        await settle(tester);
        for (var round = 2; round <= rounds; round++) {
          await tapTile(tester, container, AllProjectsScreen);
          await settle(tester);
          expect(find.byType(EditorScreen), findsOneWidget);
          await tapMenuEntry(tester, 'All projects');
          await settle(tester);
        }
        await expectListRightOverHome(tester);
        expect(tester.takeException(), isNull);
        expect(_texts(onDisk('a')), ['one', 'two']);
      });
    }

    testWidgets('no editor stays behind, and one Back is Home '
        '(opened from "See all")', (tester) async {
      final container = await pumpApp(tester);
      await tester.tap(find.text('1 project'));
      await settle(tester);
      await tapTile(tester, container, AllProjectsScreen);
      await settle(tester);
      expect(find.byType(EditorScreen), findsOneWidget);

      await tapMenuEntry(tester, 'All projects');
      await settle(tester);
      await expectListRightOverHome(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an edit made right before the menu opened is there', (
      tester,
    ) async {
      final container = await pumpSession(tester);
      final saves = repo.saves.length;

      controllerOf(container).addTextLayer(text: 'last');
      await tapMenuEntry(tester, 'All projects');
      await tester.pump(const Duration(milliseconds: 150));
      // Within the debounce, and within the transition: neither the timer nor
      // dispose() can have saved the edit.
      expect(editors, findsOneWidget, reason: 'still in the transition');
      await tapTile(tester, container, AllProjectsScreen);
      expect(shown(container), ['one', 'two', 'last']);

      await settle(tester);
      expect(editors, findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(_texts(onDisk('a')), ['one', 'two', 'last']);
      expect(repo.saves.length, saves + 1, reason: 'each edit is saved once');
      await closeApp(tester);
    });
  });

  group('Back, then the Home tile', () {
    for (final late in [false, true]) {
      for (final ms in [60, 150, 300, 450]) {
        testWidgets(
          'after $ms ms, ${late ? 'an edit still unsaved' : 'all '
                    'edits saved'} at Back',
          (tester) async {
            final container = await pumpSession(tester);
            if (late) controllerOf(container).addTextLayer(text: 'last');
            final session = ['one', 'two', if (late) 'last'];

            await tester.binding.handlePopRoute();
            await tester.pump();
            await tester.pump(Duration(milliseconds: ms));
            await tapTile(tester, container, HomeScreen);
            expect(shown(container), session);

            await settle(tester);
            expect(find.byType(EditorScreen), findsOneWidget);
            expect(editors, findsOneWidget);
            expect(tester.takeException(), isNull);
            expect(_texts(onDisk('a')), session);
            await closeApp(tester);
          },
        );
      }
    }
  });

  group('while the project is read', () {
    testWidgets('a second tap opens no second editor', (tester) async {
      final container = await pumpApp(tester);
      final before = container.read(editorControllerProvider).loadId;

      final hold = repo.loadHold = Completer<void>();
      await tester.tap(tileOn(HomeScreen));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(tileOn(HomeScreen));
      await tester.pump();
      expect(repo.loads, 2);
      hold.complete();
      await settle(tester);

      expect(container.read(editorControllerProvider).loadId, before + 1);
      expect(editors, findsOneWidget);
    });

    testWidgets('Back from All projects cancels the opening', (tester) async {
      final container = await pumpApp(tester);
      final before = container.read(editorControllerProvider).loadId;
      await tapMenuEntry(tester, 'All projects');
      await settle(tester);

      final hold = repo.loadHold = Completer<void>();
      await tester.tap(tileOn(AllProjectsScreen));
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(AllProjectsScreen, skipOffstage: false), findsNothing);
      hold.complete();
      await settle(tester);

      expect(tester.takeException(), isNull);
      expect(container.read(editorControllerProvider).loadId, before);
      expect(editors, findsNothing);
      expect(find.byType(HomeScreen), findsOneWidget);
    });
  });

  group('without a readable file the listed copy opens', () {
    for (final (name, breakFile) in [
      ('missing', (File f) => f.deleteSync()),
      ('cut off', (File f) => f.writeAsStringSync('{"id":')),
    ]) {
      testWidgets(name, (tester) async {
        final container = await pumpApp(tester);
        breakFile(File('${tmp.path}/projects/a.json'));

        await tapTile(tester, container, HomeScreen);
        await settle(tester);

        expect(tester.takeException(), isNull);
        expect(find.byType(EditorScreen), findsOneWidget);
        expect(shown(container), ['one']);
      });
    }
  });

  group('a slow write', () {
    testWidgets('of a new project puts it on Home once it lands', (
      tester,
    ) async {
      final container = await pumpApp(tester);
      await tapMenuEntry(tester, 'New project');
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('size-sheet-confirm')));
      await settle(tester);
      final id = container.read(editorControllerProvider).project.id;
      expect(id, isNot('a'));

      final hold = repo.saveHold = Completer<void>();
      controllerOf(container).addTextLayer(text: 'first');
      expect(repo.saves, isEmpty);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(editors, findsNothing, reason: 'the transition is over');
      expect(find.byType(ProjectTile), findsOneWidget, reason: 'only Alpha');

      hold.complete();
      await settle(tester);
      expect(find.byType(ProjectTile), findsNWidgets(2));
      expect(repo.saves.map((p) => p.id), [id], reason: 'written once');
    });

    testWidgets('does not lose an edit made during it, right before Back', (
      tester,
    ) async {
      final container = await pumpSession(tester);

      final hold = repo.saveHold = Completer<void>();
      controllerOf(container).addTextLayer(text: 'three');
      await tester.pump(pastSaveDelay);
      expect(_texts(repo.saves.last), ['one', 'two', 'three']);
      controllerOf(container).addTextLayer(text: 'four');
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(editors, findsNothing, reason: 'the transition is over');
      expect(_texts(onDisk('a')), ['one', 'two'], reason: 'held');

      hold.complete();
      await settle(tester);
      expect(_texts(onDisk('a')), ['one', 'two', 'three', 'four']);
    });

    testWidgets('does not forget an edit made while it ran', (tester) async {
      final container = await pumpSession(tester);

      final hold = repo.saveHold = Completer<void>();
      controllerOf(container).addTextLayer(text: 'three');
      await tester.pump(pastSaveDelay);
      controllerOf(container).addTextLayer(text: 'four');
      expect(_texts(onDisk('a')), ['one', 'two'], reason: 'held');
      hold.complete();
      await io(tester);
      expect(_texts(onDisk('a')), ['one', 'two', 'three']);

      await tester.pump(pastSaveDelay);
      await io(tester);
      expect(_texts(onDisk('a')), ['one', 'two', 'three', 'four']);
      await closeApp(tester);
    });

    testWidgets('is not followed by another before the edits pause', (
      tester,
    ) async {
      final container = await pumpSession(tester);
      final controller = controllerOf(container);
      final saves = repo.saves.length;
      void drag(double x) => controller.updateTransform(
        'l_1',
        LayerTransform(position: Offset(x, 0)),
      );

      final hold = repo.saveHold = Completer<void>();
      drag(1);
      await tester.pump(saveDelay);
      expect(repo.saves.length, saves + 1);
      for (var x = 2; x <= 20; x++) {
        await tester.pump(const Duration(milliseconds: 100));
        drag(x.toDouble());
        if (x == 10) hold.complete();
        await io(tester);
        expect(repo.saves.length, saves + 1, reason: 'still dragging, x = $x');
      }
      expect(onDisk('a').frames.single.layers.first.transform.position.dx, 1);

      await tester.pump(saveDelay - const Duration(milliseconds: 1));
      expect(repo.saves.length, saves + 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(repo.saves.length, saves + 2);
      await io(tester);
      expect(onDisk('a').frames.single.layers.first.transform.position.dx, 20);
      await closeApp(tester);
    });
  });
}

Project _alpha() => Project(
  id: 'a',
  name: 'Alpha',
  canvasWidth: 1080,
  canvasHeight: 1080,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  frames: const [
    Frame(
      id: 'a_f0',
      layers: [
        TextLayer(id: 'l_1', name: 'one', text: 'one', fontFamily: 'Manrope'),
      ],
    ),
  ],
);

List<String> _texts(Project project) => [
  for (final layer in project.currentFrame.layers.whereType<TextLayer>())
    layer.text,
];

/// The real repository, with a hold on saves and loads and a count of the calls
/// doing I/O.
class _HoldingRepo extends ProjectRepository {
  _HoldingRepo(Directory dir) : super(baseDir: dir);

  /// Every save asked for, in order, also a held one.
  final List<Project> saves = [];

  /// How many loads were asked for.
  int loads = 0;

  /// While set and not completed, calls wait here before they do anything.
  /// Calls on one hold go on in the order they came.
  Completer<void>? saveHold;
  Completer<void>? loadHold;

  /// The calls past their hold that have not returned.
  int working = 0;

  Future<T> _run<T>(Completer<void>? hold, Future<T> Function() call) async {
    if (hold != null && !hold.isCompleted) await hold.future;
    working++;
    try {
      return await call();
    } finally {
      working--;
    }
  }

  @override
  Future<void> save(Project project) {
    saves.add(project);
    return _run(saveHold, () => super.save(project));
  }

  @override
  Future<Project?> load(String id) {
    loads++;
    return _run(loadHold, () => super.load(id));
  }

  @override
  Future<List<Project>> list() => _run(null, super.list);
}
