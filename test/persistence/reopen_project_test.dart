import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chromis/app/router.dart';
import 'package:chromis/core/models/frame.dart';
import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/rendering/canvas_geometry.dart';
import 'package:chromis/core/theme/app_theme.dart';
import 'package:chromis/features/editor/editor_screen.dart';
import 'package:chromis/features/editor/services/image_import.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/editor/widgets/project_canvas.dart';
import 'package:chromis/features/go_pro/iap.dart';
import 'package:chromis/features/grid/grid_refit.dart';
import 'package:chromis/features/grid/grid_templates.dart';
import 'package:chromis/features/home/all_projects_screen.dart';
import 'package:chromis/features/home/home_screen.dart';
import 'package:chromis/features/home/project_repository.dart';
import 'package:chromis/features/home/widgets/project_tile.dart';
import 'package:chromis/features/settings/settings_screen.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:image/image.dart' as img;

import '../support/surface.dart';
import '../support/test_disk.dart';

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
///
/// The same harness on a disk that is full for a while (#114): the edits that
/// could not be saved belong to the repository, and the editor's own retry no
/// longer brings a deleted project back or writes over a reopened one. There
/// too: a project that Home saves itself, from a photo or a Rename (#116).
///
/// And Duplicate, from the menu of a tile: it lists a copy or says that it made
/// none (#119). Duplicate and Delete also when All projects is left before they
/// are done.
///
/// And the photos that Home imports for a new project (#122): Home is covered
/// meanwhile, and a project that is opened all the same is left alone.
///
/// And photos whose pick was answered while Android had ended the app (#123).
/// Home asks for them at its start and is not covered, so the user can be
/// anywhere when they arrive.
void main() {
  final en = lookupAppLocalizations(const Locale('en'));

  /// The autosave debounce.
  const saveDelay = Duration(milliseconds: 800);

  /// Past it.
  const pastSaveDelay = Duration(seconds: 1);

  late Directory tmp;
  late TestDisk disk;
  late _HoldingRepo repo;

  setUp(() {
    ProjectCanvas.existsCache.clear();
    tmp = Directory.systemTemp.createTempSync('chromis_reopen');
    disk = TestDisk();
    repo = _HoldingRepo(tmp, disk);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// Lets the repository finish everything the test does not hold. No fake time
  /// passes: no timer fires and no transition moves on.
  Future<void> io(WidgetTester tester) async {
    await tester.pump();
    // A save is flushed to the device, which takes seconds on a busy disk.
    final waited = Stopwatch()..start();
    while (repo.working + disk.working > 0) {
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
  Future<ProviderContainer> pumpApp(
    WidgetTester tester, {
    ImageImportService? imports,
    Locale? locale,
  }) async {
    File('${tmp.path}/projects/a.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(_alpha().toJson()));
    setSurface(tester, const Size(412, 915));
    final container = ProviderContainer(
      overrides: [
        projectRepositoryProvider.overrideWithValue(repo),
        isProProvider.overrideWithValue(true),
        if (imports != null)
          imageImportServiceProvider.overrideWithValue(imports),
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
          locale: locale,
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

  Finder tileOn(Type screen, [String name = 'Alpha']) => find.descendant(
    of: find.byType(screen),
    matching: find.widgetWithText(ProjectTile, name),
  );

  Finder tilesOn(Type screen) => find.descendant(
    of: find.byType(screen),
    matching: find.byType(ProjectTile),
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

  /// The app on All projects, opened from the menu on Home.
  Future<void> openAllProjects(WidgetTester tester) async {
    await pumpApp(tester);
    await tapMenuEntry(tester, 'All projects');
    await settle(tester);
  }

  /// Back to Home, with All projects gone: a `ref` of it throws from here on.
  Future<void> leaveAllProjects(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(AllProjectsScreen, skipOffstage: false), findsNothing);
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

  /// Plays 10 s, which is two tries of a write that failed. Each finishes before
  /// time moves on.
  Future<void> playRetries(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 1));
      await io(tester);
    }
  }

  /// Plays until the next try has found the disk full as well.
  Future<void> playFailedRetry(WidgetTester tester) async {
    final refused = disk.refused;
    for (var i = 0; i < 10 && disk.refused == refused; i++) {
      await tester.pump(const Duration(seconds: 1));
      await io(tester);
    }
    expect(disk.refused, refused + 1, reason: 'it was tried again');
  }

  /// Adds [text] to the open project while the disk is full, and takes the
  /// error that the editor reports for it.
  Future<void> addUnsaved(
    WidgetTester tester,
    ProviderContainer container,
    String text,
  ) async {
    disk.full = true;
    final refused = disk.refused;
    controllerOf(container).addTextLayer(text: text);
    await tester.pump(pastSaveDelay);
    await io(tester);
    expect(disk.refused, refused + 1);
    expect(tester.takeException(), isA<FileSystemException>());
  }

  Future<void> backToHome(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(editors, findsNothing);
  }

  /// Picks [label] from the menu of Alpha's tile on [screen].
  Future<void> tapTileMenu(
    WidgetTester tester,
    String label, {
    Type screen = HomeScreen,
  }) async {
    await tester.longPress(tileOn(screen));
    await settle(tester);
    await tester.tap(find.widgetWithText(ListTile, label));
    await settle(tester);
  }

  /// Renames Alpha from the menu of its tile on [screen].
  Future<void> rename(
    WidgetTester tester,
    String name, {
    Type screen = HomeScreen,
  }) async {
    await tapTileMenu(tester, 'Rename', screen: screen);
    // In the dialog: All projects has a search field of its own.
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      name,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Save'));
    await settle(tester);
  }

  /// What the toasts say from now on. A toast is announced to a screen reader;
  /// the pill itself may come and go between two looks at the tree.
  List<String> recordToasts(WidgetTester tester) {
    final messages = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    void onAccessibility(Future<Object?> Function(Object?)? handler) =>
        messenger.setMockDecodedMessageHandler<Object?>(
          SystemChannels.accessibility,
          handler,
        );
    onAccessibility((message) async {
      if (message case {'data': {'message': final String text}}) {
        messages.add(text);
      }
      return null;
    });
    addTearDown(() => onAccessibility(null));
    return messages;
  }

  /// The projects Home lists, each as its name and texts.
  List<List<String>> listed(ProviderContainer container) => [
    for (final p in container.read(savedProjectsProvider).requireValue)
      [p.name, ..._texts(p)],
  ];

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

  group('an autosave failed, then', () {
    for (final editorGone in [false, true]) {
      testWidgets('Delete on Home: the project does not come back '
          '(it failed ${editorGone ? 'after' : 'before'} Back)', (
        tester,
      ) async {
        final container = await pumpSession(tester);
        if (editorGone) {
          final hold = repo.saveHold = Completer<void>();
          controllerOf(container).addTextLayer(text: 'three');
          await backToHome(tester);
          disk.full = true;
          hold.complete();
          await io(tester);
          expect(tester.takeException(), isA<FileSystemException>());
        } else {
          await addUnsaved(tester, container, 'three');
          await backToHome(tester);
        }

        await tapTileMenu(tester, 'Delete');
        await tester.tap(find.widgetWithText(TextButton, 'Delete'));
        await settle(tester);
        expect(find.byType(ProjectTile), findsNothing);
        disk.full = false;
        await playRetries(tester);

        expect(File('${tmp.path}/projects/a.json').existsSync(), isFalse);
        expect(find.byType(ProjectTile), findsNothing);
        expect(tester.takeException(), isNull);
        await closeApp(tester);
      });
    }

    testWidgets('the project is opened again: the edit is there, and the next '
        'one is saved on top of it', (tester) async {
      final container = await pumpSession(tester);
      await addUnsaved(tester, container, 'three');
      await backToHome(tester);

      disk.full = false;
      await tapTile(tester, container, HomeScreen);
      expect(shown(container), ['one', 'two', 'three']);
      await settle(tester);
      controllerOf(container).addTextLayer(text: 'four');
      await tester.pump(pastSaveDelay);
      await io(tester);
      await playRetries(tester);

      expect(shown(container), ['one', 'two', 'three', 'four']);
      expect(_texts(onDisk('a')), ['one', 'two', 'three', 'four']);
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    });

    testWidgets('Home: it lists the edit at once, and the edit is saved when '
        'there is room', (tester) async {
      // Not pumpSession(): "two" would be saved there, and that alone makes the
      // editor refresh Home's list.
      final container = await pumpApp(tester);
      await tapTile(tester, container, HomeScreen);
      await settle(tester);
      await addUnsaved(tester, container, 'three');
      await backToHome(tester);

      await playFailedRetry(tester);
      expect(listed(container), [
        ['Alpha', 'one', 'three'],
      ]);
      expect(_texts(onDisk('a')), ['one']);
      expect(tester.takeException(), isNull, reason: 'nobody asked for it');

      disk.full = false;
      await playRetries(tester);
      expect(_texts(onDisk('a')), ['one', 'three']);
      expect(disk.landed.length, 1);
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    });

    testWidgets('Home: a new project that has no file yet is listed, and is '
        'saved when there is room', (tester) async {
      final container = await pumpApp(tester);
      await tapMenuEntry(tester, 'New project');
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('size-sheet-confirm')));
      await settle(tester);
      final id = container.read(editorControllerProvider).project.id;
      await addUnsaved(tester, container, 'first');
      await backToHome(tester);

      await playFailedRetry(tester);
      expect(find.byType(ProjectTile), findsNWidgets(2));
      expect(File('${tmp.path}/projects/$id.json').existsSync(), isFalse);
      expect(tester.takeException(), isNull, reason: 'nobody asked for it');

      disk.full = false;
      await playRetries(tester);
      expect(_texts(onDisk(id)), ['first']);
      expect(find.byType(ProjectTile), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    });

    testWidgets('more edits: one message, and one write with the newest', (
      tester,
    ) async {
      final messages = recordToasts(tester);
      final container = await pumpSession(tester);
      await addUnsaved(tester, container, 'three');
      await addUnsaved(tester, container, 'four');
      disk.full = false;
      disk.landed.clear();
      controllerOf(container).addTextLayer(text: 'five');
      await tester.pump(pastSaveDelay);
      await io(tester);
      await playRetries(tester);

      expect(messages, [startsWith("Couldn't save")]);
      expect(disk.landed.map(_texts), [
        ['one', 'two', 'three', 'four', 'five'],
      ]);
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    });

    for (final roomFirst in [true, false]) {
      testWidgets('Rename on Home, with room ${roomFirst ? 'before' : 'after'} '
          'it: the new name and the edit are saved', (tester) async {
        final toasts = recordToasts(tester);
        final container = await pumpSession(tester);
        await addUnsaved(tester, container, 'three');
        await backToHome(tester);

        if (roomFirst) disk.full = false;
        toasts.clear(); // the editor's own, about "three"
        await rename(tester, 'Beta');
        expect(toasts, [if (!roomFirst) en.saveRetrying]);
        // Before the next try, which changes nothing in the list.
        expect(tileOn(HomeScreen, 'Beta'), findsOneWidget);
        expect(tester.takeException(), isNull);
        disk.full = false;
        await playRetries(tester);

        expect(onDisk('a').name, 'Beta');
        expect(_texts(onDisk('a')), ['one', 'two', 'three']);
        expect(tester.takeException(), isNull);
        await closeApp(tester);
      });
    }
  });

  group('a Rename in All projects on a full disk', () {
    testWidgets('is reported, listed there at once, and saved later', (
      tester,
    ) async {
      final toasts = recordToasts(tester);
      await openAllProjects(tester);
      disk.full = true;

      await rename(tester, 'Beta', screen: AllProjectsScreen);
      expect(toasts, [en.saveRetrying]);
      expect(tileOn(AllProjectsScreen, 'Beta'), findsOneWidget);
      expect(tester.takeException(), isNull);

      disk.full = false;
      await playRetries(tester);
      expect(onDisk('a').name, 'Beta');
    });

    testWidgets('that fails after Back still puts the new name on Home', (
      tester,
    ) async {
      await openAllProjects(tester);
      disk.full = true;

      final hold = repo.saveHold = Completer<void>();
      await rename(tester, 'Beta', screen: AllProjectsScreen);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(AllProjectsScreen, skipOffstage: false), findsNothing);
      expect(tileOn(HomeScreen), findsOneWidget, reason: 'the write is held');

      hold.complete();
      await settle(tester);
      expect(disk.refused, 1);
      expect(tester.takeException(), isNull);
      expect(tileOn(HomeScreen, 'Beta'), findsOneWidget);

      disk.full = false;
      await playRetries(tester);
      expect(onDisk('a').name, 'Beta');
    });
  });

  group('Duplicate', () {
    for (final screen in [HomeScreen, AllProjectsScreen]) {
      final where = screen == HomeScreen ? 'on Home' : 'in All projects';

      Future<void> open(WidgetTester tester) async {
        if (screen == HomeScreen) {
          await pumpApp(tester);
        } else {
          await openAllProjects(tester);
        }
      }

      testWidgets('$where lists the copy and says nothing', (tester) async {
        final toasts = recordToasts(tester);
        await open(tester);

        await tapTileMenu(tester, 'Duplicate', screen: screen);
        expect(tileOn(screen), findsOneWidget);
        expect(tileOn(screen, 'Alpha copy'), findsOneWidget);
        expect(toasts, isEmpty);
        expect(tester.takeException(), isNull);
      });

      testWidgets('$where on a full disk says so, and no copy appears later', (
        tester,
      ) async {
        final toasts = recordToasts(tester);
        await open(tester);
        disk.full = true;

        await tapTileMenu(tester, 'Duplicate', screen: screen);
        expect(toasts, [en.duplicateProjectFailed]);
        expect(tilesOn(screen), findsOneWidget);
        expect(tester.takeException(), isNull);

        disk.full = false;
        await playRetries(tester);
        expect(tilesOn(screen), findsOneWidget);
        expect(disk.landed, isEmpty);
        expect(tester.takeException(), isNull);
      });

      testWidgets('$where of a file that cannot be read says so, and the tile '
          'goes', (tester) async {
        final toasts = recordToasts(tester);
        await open(tester);
        // Cut off after the app has listed it.
        File('${tmp.path}/projects/a.json').writeAsStringSync('{"id":');

        await tapTileMenu(tester, 'Duplicate', screen: screen);
        expect(toasts, [en.duplicateProjectFailed]);
        expect(tilesOn(screen), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('on Home in Polish names the copy in Polish', (tester) async {
      final toasts = recordToasts(tester);
      await pumpApp(tester, locale: const Locale('pl'));

      await tapTileMenu(tester, 'Duplikuj');
      expect(tileOn(HomeScreen, 'Alpha (kopia)'), findsOneWidget);
      expect(toasts, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('All projects left before the work is done', () {
    for (final full in [true, false]) {
      testWidgets('Duplicate, ${full ? 'then the disk is full' : 'with room'}: '
          'Home lists what is there', (tester) async {
        await openAllProjects(tester);
        // Not repo.saveHold: a copy is not written through save().
        final hold = disk.hold = Completer<void>();
        await tapTileMenu(tester, 'Duplicate', screen: AllProjectsScreen);
        await leaveAllProjects(tester);
        expect(
          tilesOn(HomeScreen),
          findsOneWidget,
          reason: 'the write is held',
        );

        disk.full = full;
        hold.complete();
        await settle(tester);
        expect(tilesOn(HomeScreen), findsNWidgets(full ? 1 : 2));
        expect(tileOn(HomeScreen), findsOneWidget);
        expect(
          tileOn(HomeScreen, 'Alpha copy'),
          full ? findsNothing : findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('Delete: Home has no tile of it', (tester) async {
      await openAllProjects(tester);
      final hold = repo.deleteHold = Completer<void>();
      await tapTileMenu(tester, 'Delete', screen: AllProjectsScreen);
      await tester.tap(find.widgetWithText(TextButton, 'Delete'));
      await settle(tester);
      await leaveAllProjects(tester);
      expect(tilesOn(HomeScreen), findsOneWidget, reason: 'the delete is held');

      hold.complete();
      await settle(tester);
      expect(find.byType(ProjectTile), findsNothing);
      expect(File('${tmp.path}/projects/a.json').existsSync(), isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  group('Open a photo on a full disk', () {
    /// Taps "Open a photo" and waits until the first save has been refused.
    Future<ProviderContainer> openPhoto(WidgetTester tester) async {
      final container = await pumpApp(tester, imports: _OnePhoto());
      disk.full = true;
      // Outside runAsync, so that the next try is timed in fake time.
      await tester.tap(find.text('Open a photo'));
      // The flow reads the photo to measure it, which [io] does not wait for.
      for (var i = 0; i < 5000 && disk.refused == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
        await tester.pump();
      }
      expect(disk.refused, 1);
      await settle(tester);
      expect(find.byType(EditorScreen), findsOneWidget);
      return container;
    }

    testWidgets('the editor stays open: the project is saved when there is '
        'room, without an edit', (tester) async {
      final toasts = recordToasts(tester);
      final container = await openPhoto(tester);
      final id = container.read(editorControllerProvider).project.id;
      expect(toasts, [en.saveRetrying]);

      disk.full = false;
      await playRetries(tester);

      expect(disk.landed.map((p) => p.id), [id]);
      expect(_photos(onDisk(id)), [_OnePhoto.path]);
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    });

    testWidgets('Back to Home while it is still full: the project is listed, '
        'and saved later', (tester) async {
      final container = await openPhoto(tester);
      final id = container.read(editorControllerProvider).project.id;
      await backToHome(tester);

      expect(find.byType(ProjectTile), findsNWidgets(2));
      expect(File('${tmp.path}/projects/$id.json').existsSync(), isFalse);

      disk.full = false;
      await playRetries(tester);
      expect(_photos(onDisk(id)), [_OnePhoto.path]);
      expect(find.byType(ProjectTile), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    });
  });
  group('photos picked on Home', () {
    final cover = find.text(en.working);

    Future<ProviderContainer> pumpHome(WidgetTester tester, _HeldPick pick) =>
        pumpApp(tester, imports: pick);

    /// Starts [flow] up to the gallery, where [pick] holds it. Photo Grid is
    /// left on its two cells.
    Future<void> start(WidgetTester tester, _Flow flow, _HeldPick pick) async {
      switch (flow) {
        case _Flow.photo:
          await tester.tap(find.text('Open a photo'));
        case _Flow.grid:
          await tester.tap(find.text('New project'));
          await settle(tester);
          await tester.tap(find.byKey(const ValueKey('new-project-grid')));
          await settle(tester);
          await tester.tap(find.byKey(const ValueKey('grid-setup-create')));
      }
      await settle(tester);
      expect(pick.asked, 1);
      expect(editors, findsNothing);
    }

    /// Waits until save number [count] has been asked for. The flow reads the
    /// photos to measure them, which [io] does not wait for.
    Future<void> untilSaved(WidgetTester tester, [int count = 1]) async {
      for (var i = 0; i < 3000 && repo.saves.length < count; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
        await tester.pump();
      }
      expect(repo.saves, hasLength(count), reason: 'the new project is saved');
    }

    String fileOf(String id) =>
        File('${tmp.path}/projects/$id.json').readAsStringSync();

    /// What [openProject] does once it has read [id].
    Future<void> openMeanwhile(
      WidgetTester tester,
      ProviderContainer container,
      String id,
    ) async {
      controllerOf(container).loadProject(onDisk(id));
      unawaited(
        tester.element(find.byType(HomeScreen)).pushNamed(Routes.editor),
      );
      await settle(tester);
      expect(editors, findsOneWidget);
    }

    /// [open] was opened while [photos] were on their way to a new project. It
    /// is untouched ([file] is its text from before), and one Back leads to
    /// Home, which lists the new project.
    Future<void> expectBoth(
      WidgetTester tester,
      ProviderContainer container, {
      required String open,
      required String file,
      required List<String> photos,
    }) async {
      final tiles = Directory('${tmp.path}/projects').listSync().length;
      expect(tester.takeException(), isNull);
      expect(fileOf(open), file);
      expect(container.read(editorControllerProvider).project, onDisk(open));
      expect(editors, findsOneWidget);
      final made = repo.saves.single.id;
      expect(made, isNot(open));
      expect(_photos(onDisk(made)), photos);

      await backToHome(tester);
      expect(cover, findsNothing);
      expect(tileOn(HomeScreen, 'Untitled'), findsOneWidget);
      expect(tilesOn(HomeScreen), findsNWidgets(tiles));
    }

    for (final flow in _Flow.values) {
      testWidgets('${flow.label}: Home is covered while they are imported', (
        tester,
      ) async {
        final pick = _HeldPick();
        final container = await pumpHome(tester, pick);
        await start(tester, flow, pick);
        final loadId = container.read(editorControllerProvider).loadId;

        Future<void> expectCovered(String after) async {
          await settle(tester);
          expect(cover, findsOneWidget, reason: after);
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          expect(repo.loads, 0, reason: after);
          expect(
            container.read(editorControllerProvider).loadId,
            loadId,
            reason: after,
          );
          expect(pick.asked, 1, reason: after);
          expect(find.byType(BottomSheet), findsNothing, reason: after);
          expect(find.byType(Drawer), findsNothing, reason: after);
          expect(editors, findsNothing, reason: after);
        }

        await expectCovered('the start');
        for (final (what, finder) in [
          ('a tile', tileOn(HomeScreen)),
          ('New project', find.text('New project')),
          ('Open a photo', find.text('Open a photo')),
          ('the menu button', find.byIcon(Icons.menu)),
        ]) {
          await tester.tapAt(tester.getCenter(finder));
          await expectCovered('a tap on $what');
        }
        await tester.dragFrom(const Offset(2, 450), const Offset(300, 0));
        await expectCovered('a swipe from the left edge');
      });

      for (final failed in [false, true]) {
        testWidgets('${flow.label}: Home can be used again after a pick that '
            '${failed ? 'failed' : 'was cancelled'}', (tester) async {
          final pick = _HeldPick();
          final container = await pumpHome(tester, pick);
          await start(tester, flow, pick);

          failed ? pick.fail() : pick.done([]);
          await settle(tester);
          if (flow == _Flow.grid) await backToHome(tester);
          expect(cover, findsNothing);
          expect(editors, findsNothing);
          expect(repo.saves, isEmpty);

          await tapTile(tester, container, HomeScreen);
          await settle(tester);
          expect(find.byType(EditorScreen), findsOneWidget);
          expect(shown(container), ['one']);
          expect(tester.takeException(), isNull);
        });
      }

      testWidgets('${flow.label}: Home stays covered during the first save, '
          'and the editor opens on the last photo', (tester) async {
        final photos = [
          for (final (i, (w, h)) in [
            (40, 20),
            if (flow == _Flow.grid) (20, 40),
          ].indexed)
            (File('${tmp.path}/$i.png')..writeAsBytesSync(
                  img.encodePng(img.Image(width: w, height: h)),
                ))
                .path,
        ];
        final pick = _HeldPick();
        final container = await pumpHome(tester, pick);
        await start(tester, flow, pick);
        final loadId = container.read(editorControllerProvider).loadId;

        final hold = repo.saveHold = Completer<void>();
        pick.done(photos);
        await untilSaved(tester);
        await settle(tester);
        expect(cover, findsOneWidget);
        await tester.tapAt(tester.getCenter(tileOn(HomeScreen)));
        await settle(tester);
        expect(repo.loads, 0);
        expect(container.read(editorControllerProvider).loadId, loadId);
        expect(editors, findsNothing);

        hold.complete();
        await settle(tester);
        expect(find.byType(EditorScreen), findsOneWidget);
        expect(editors, findsOneWidget);
        final state = container.read(editorControllerProvider);
        final layers = state.layers.cast<ImageLayer>();
        expect(state.selectedLayerId, layers.last.id);
        expect(onDisk(state.project.id), state.project);
        expect(_photos(state.project), photos);
        // Each photo was measured: it fills the canvas, or its cell.
        switch (flow) {
          case _Flow.photo:
            expect(state.project.canvasWidth, 40);
            expect(state.project.canvasHeight, 20);
            expect(layers.single.transform.scale, 40 / kLayerFitBoxSide);
          case _Flow.grid:
            expect(layers.map((l) => l.cellId), ['c0', 'c1']);
            for (final (layer, size) in [
              (layers.first, const Size(40, 20)),
              (layers.last, const Size(20, 40)),
            ]) {
              expect(
                layer.transform,
                placeInCell(state.project, layer.cellId!, size),
              );
            }
        }

        await backToHome(tester);
        expect(tilesOn(HomeScreen), findsNWidgets(2));
        await tapTile(tester, container, HomeScreen);
        await settle(tester);
        expect(shown(container), ['one']);
        expect(tester.takeException(), isNull);
      });

      testWidgets('${flow.label}: they are saved also when Home is gone', (
        tester,
      ) async {
        final photos = ['/new/1.jpg', if (flow == _Flow.grid) '/new/2.jpg'];
        final pick = _HeldPick();
        final container = await pumpHome(tester, pick);
        await start(tester, flow, pick);

        await tester.pumpWidget(const SizedBox());
        pick.done(photos);
        await untilSaved(tester);
        await settle(tester);
        final made = repo.saves.single.id;
        expect(_photos(onDisk(made)), photos);
        expect(
          container.read(editorControllerProvider).project.id,
          isNot(made),
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a second tap before the cover is up asks once, and leaves the '
        'cover', (tester) async {
      final pick = _HeldPick();
      await pumpHome(tester, pick);
      await tester.tap(find.text('Open a photo'));
      await tester.tap(find.text('Open a photo'));
      await settle(tester);
      expect(pick.asked, 1);
      expect(cover, findsOneWidget);
    });

    testWidgets('a screen reader finds the cover and not what is under it', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final pick = _HeldPick();
      await pumpHome(tester, pick);
      final alpha = find.semantics.byLabel(RegExp('Alpha'));
      expect(alpha, findsOne);

      await start(tester, _Flow.photo, pick);
      expect(alpha, findsNothing);
      expect(find.semantics.byLabel(en.working), findsOne);

      pick.done([]);
      await settle(tester);
      expect(alpha, findsOne);
      semantics.dispose();
    });

    testWidgets('the cover does not rebuild the page, whose banner would ask '
        'for a new ad', (tester) async {
      final pick = _HeldPick();
      await pumpHome(tester, pick);
      Element page() => tester.element(
        find.descendant(
          of: find.byType(HomeScreen),
          matching: find.byType(Scaffold),
        ),
      );
      final before = page();

      await start(tester, _Flow.photo, pick);
      expect(page(), same(before));
      pick.done([]);
      await settle(tester);
      expect(page(), same(before));
    });

    testWidgets('the label on the cover is not underlined', (tester) async {
      final pick = _HeldPick();
      await pumpHome(tester, pick);
      await start(tester, _Flow.photo, pick);
      // What Flutter gives a text without a Material above it.
      final style = tester.renderObject<RenderParagraph>(cover).text.style!;
      expect(style.decoration, anyOf(isNull, TextDecoration.none));
    });

    group('with another project opened meanwhile:', () {
      const two = ['/new/1.jpg', '/new/2.jpg'];

      /// "Beta" beside Alpha: a collage with a photo in both of its cells, which
      /// have the ids that every collage gives its cells.
      void putBeta() => File('${tmp.path}/projects/b.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode(_beta().toJson()));

      for (final (name, id) in [('a collage', 'b'), ('no collage', 'a')]) {
        testWidgets('Photo Grid leaves it alone ($name)', (tester) async {
          putBeta();
          final file = jsonEncode((id == 'b' ? _beta() : _alpha()).toJson());
          final pick = _HeldPick();
          final container = await pumpHome(tester, pick);
          await start(tester, _Flow.grid, pick);

          await openMeanwhile(tester, container, id);
          pick.done(two);
          await untilSaved(tester);
          await settle(tester);
          await expectBoth(
            tester,
            container,
            open: id,
            file: file,
            photos: two,
          );
        });
      }

      testWidgets('"Open a photo" leaves it alone', (tester) async {
        final pick = _HeldPick();
        final container = await pumpHome(tester, pick);
        final file = fileOf('a');
        await start(tester, _Flow.photo, pick);

        await openMeanwhile(tester, container, 'a');
        pick.done(['/new/1.jpg']);
        await untilSaved(tester);
        await settle(tester);
        await expectBoth(
          tester,
          container,
          open: 'a',
          file: file,
          photos: ['/new/1.jpg'],
        );
      });

      testWidgets('"Open a photo" leaves it alone, opened during the first '
          'save', (tester) async {
        final pick = _HeldPick();
        final container = await pumpHome(tester, pick);
        final file = fileOf('a');
        await start(tester, _Flow.photo, pick);

        final hold = repo.saveHold = Completer<void>();
        pick.done(['/new/1.jpg']);
        await untilSaved(tester);
        await openMeanwhile(tester, container, 'a');
        hold.complete();
        await settle(tester);
        await expectBoth(
          tester,
          container,
          open: 'a',
          file: file,
          photos: ['/new/1.jpg'],
        );
      });

      testWidgets('"Open a photo" leaves it alone, tapped before and still '
          'being read', (tester) async {
        final pick = _HeldPick();
        final container = await pumpHome(tester, pick);
        final file = fileOf('a');

        final hold = repo.loadHold = Completer<void>();
        await tester.tap(tileOn(HomeScreen));
        await tester.pump();
        await start(tester, _Flow.photo, pick);
        hold.complete();
        await settle(tester);
        expect(editors, findsOneWidget);
        pick.done(['/new/1.jpg']);
        await untilSaved(tester);
        await settle(tester);
        await expectBoth(
          tester,
          container,
          open: 'a',
          file: file,
          photos: ['/new/1.jpg'],
        );
      });

      for (final failed in [false, true]) {
        testWidgets(
          'a Photo Grid pick that ${failed ? 'failed' : 'was '
                    'cancelled'} opens nothing on top of it',
          (tester) async {
            putBeta();
            final toasts = recordToasts(tester);
            final pick = _HeldPick();
            final container = await pumpHome(tester, pick);
            await start(tester, _Flow.grid, pick);

            await openMeanwhile(tester, container, 'b');
            failed ? pick.fail() : pick.done([]);
            await settle(tester);
            expect(
              container.read(editorControllerProvider).project,
              onDisk('b'),
            );
            expect(editors, findsOneWidget);
            expect(repo.saves, isEmpty);
            expect(toasts, [if (failed) en.importPhotoFailed]);

            await backToHome(tester);
            expect(cover, findsNothing);
            expect(tilesOn(HomeScreen), findsNWidgets(2));
            expect(tester.takeException(), isNull);
          },
        );
      }
    });

    group('lost before this start, and answered', () {
      const lost = ['/lost/1.jpg'];

      /// The lost photo is in a project of its own on disk, whatever is open.
      /// Returns its id.
      String expectSaved() {
        final id = repo.saves.first.id;
        expect(_photos(onDisk(id)), lost);
        return id;
      }

      /// Home is on screen alone, without the cover, and lists [tiles] projects,
      /// the one with the lost photo among them.
      void expectHome({int tiles = 2}) {
        expect(find.byType(HomeScreen), findsOneWidget);
        expect(editors, findsNothing);
        expect(cover, findsNothing);
        expect(tilesOn(HomeScreen), findsNWidgets(tiles));
        expect(tileOn(HomeScreen, 'Untitled'), findsNWidgets(tiles - 1));
      }

      testWidgets('on an idle Home: it opens, and Home is never covered', (
        tester,
      ) async {
        final photo = File('${tmp.path}/lost.png')
          ..writeAsBytesSync(img.encodePng(img.Image(width: 40, height: 20)));
        final toasts = recordToasts(tester);
        final pick = _HeldPick(lost: true);
        final container = await pumpHome(tester, pick);
        expect(cover, findsNothing);

        final hold = repo.saveHold = Completer<void>();
        pick.lostDone([photo.path]);
        await untilSaved(tester);
        await settle(tester);
        expect(cover, findsNothing);
        expect(editors, findsNothing);

        hold.complete();
        await settle(tester);
        expect(find.byType(EditorScreen), findsOneWidget);
        expect(editors, findsOneWidget);
        final state = container.read(editorControllerProvider);
        expect(state.project.canvasWidth, 40);
        expect(state.project.canvasHeight, 20);
        expect(state.selectedLayerId, state.layers.single.id);
        expect(onDisk(state.project.id), state.project);
        expect(_photos(state.project), [photo.path]);
        expect(toasts, isEmpty);

        await backToHome(tester);
        expectHome();
        expect(tester.takeException(), isNull);
      });

      testWidgets('with the side menu open: that is still Home', (
        tester,
      ) async {
        final pick = _HeldPick(lost: true);
        await pumpHome(tester, pick);
        await tester.tap(find.byIcon(Icons.menu));
        await settle(tester);
        expect(find.byType(Drawer), findsOneWidget);

        pick.lostDone(lost);
        await untilSaved(tester);
        await settle(tester);
        expectSaved();
        expect(editors, findsOneWidget);
        await backToHome(tester);
        expect(tester.takeException(), isNull);
      });

      testWidgets('with a project opened from its tile: that one stays', (
        tester,
      ) async {
        final pick = _HeldPick(lost: true);
        final container = await pumpHome(tester, pick);
        final file = fileOf('a');
        await tapTile(tester, container, HomeScreen);
        await settle(tester);

        pick.lostDone(lost);
        await untilSaved(tester);
        await settle(tester);
        await expectBoth(
          tester,
          container,
          open: 'a',
          file: file,
          photos: lost,
        );
      });

      testWidgets('on Home again, after a project was opened: it is listed', (
        tester,
      ) async {
        final pick = _HeldPick(lost: true);
        final container = await pumpHome(tester, pick);
        await tapTile(tester, container, HomeScreen);
        await settle(tester);
        await backToHome(tester);

        pick.lostDone(lost);
        await untilSaved(tester);
        await settle(tester);
        expectSaved();
        expectHome();
        expect(tester.takeException(), isNull);
      });

      testWidgets(
        'to the second question, with a project opened and left since '
        'the first: it is listed',
        (tester) async {
          final pick = _HeldPick(lost: true);
          final container = await pumpHome(tester, pick);
          final asked = pick.lostAsked;
          await tapTile(tester, container, HomeScreen);
          // Both transitions are over before the 2 s are.
          pick.lostDone(const []);
          await settle(tester);
          await tester.binding.handlePopRoute();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await io(tester);
          expect(find.byType(HomeScreen), findsOneWidget);
          expect(pick.lostAsked, asked);

          pick.lostNext = lost;
          await tester.pump(const Duration(seconds: 1));
          expect(pick.lostAsked, asked + 1);
          await untilSaved(tester);
          await settle(tester);
          expectSaved();
          expectHome();
          expect(tester.takeException(), isNull);
        },
      );

      for (final during in ['the question', 'the first save']) {
        testWidgets('with Settings opened during $during: Settings stays', (
          tester,
        ) async {
          final pick = _HeldPick(lost: true);
          await pumpHome(tester, pick);
          final hold = repo.saveHold = Completer<void>();
          if (during == 'the first save') {
            pick.lostDone(lost);
            await untilSaved(tester);
          }
          await tapMenuEntry(tester, 'Settings');
          await settle(tester);
          expect(find.byType(SettingsScreen), findsOneWidget);
          if (during == 'the question') {
            pick.lostDone(lost);
            await untilSaved(tester);
          }

          hold.complete();
          await settle(tester);
          expectSaved();
          expect(find.byType(SettingsScreen), findsOneWidget);
          expect(editors, findsNothing);
          await tester.binding.handlePopRoute();
          await settle(tester);
          expectHome();
          expect(tester.takeException(), isNull);
        });
      }

      testWidgets('with the "New project" sheet open: the sheet stays', (
        tester,
      ) async {
        final pick = _HeldPick(lost: true);
        await pumpHome(tester, pick);
        await tester.tap(find.text('New project'));
        await settle(tester);
        expect(find.byType(BottomSheet), findsOneWidget);

        pick.lostDone(lost);
        await untilSaved(tester);
        await settle(tester);
        expectSaved();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(editors, findsNothing);
        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(find.byType(BottomSheet), findsNothing);
        expectHome();
        expect(tester.takeException(), isNull);
      });

      for (final flow in _Flow.values) {
        testWidgets('while ${flow.label} waits for its pick: Home stays '
            'covered, and the pick opens', (tester) async {
          final pick = _HeldPick(lost: true);
          final container = await pumpHome(tester, pick);
          await start(tester, flow, pick);

          pick.lostDone(lost);
          await untilSaved(tester);
          await settle(tester);
          final saved = expectSaved();
          expect(cover, findsOneWidget);
          expect(editors, findsNothing);

          pick.done(['/new/1.jpg']);
          await untilSaved(tester, 2);
          await settle(tester);
          expect(editors, findsOneWidget);
          final open = container.read(editorControllerProvider).project;
          expect(open.id, isNot(saved));
          expect(_photos(open), ['/new/1.jpg']);
          expect(onDisk(open.id), open);

          await backToHome(tester);
          expectHome(tiles: 3);
          expect(tester.takeException(), isNull);
        });
      }

      testWidgets('with Home gone: it is saved', (tester) async {
        final pick = _HeldPick(lost: true);
        final container = await pumpHome(tester, pick);
        await tester.pumpWidget(const SizedBox());

        pick.lostDone(lost);
        await untilSaved(tester);
        await settle(tester);
        final id = expectSaved();
        expect(container.read(editorControllerProvider).project.id, isNot(id));
        expect(tester.takeException(), isNull);
      });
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

/// Two photos side by side.
Project _beta() {
  final project = Project.empty(
    id: 'b',
    name: 'Beta',
    createdAt: DateTime(2026),
  ).copyWith(grid: GridSpec(root: gridTemplatesFor(2).first.root));
  return project.copyWith(
    frames: [
      Frame(
        id: 'b_f0',
        layers: [
          for (final (i, cellId) in ['c0', 'c1'].indexed)
            ImageLayer(
              id: 'l_$i',
              name: 'Photo $i',
              assetPath: '/b/$i.jpg',
              cellId: cellId,
              transform: placeInCell(project, cellId, null)!,
            ),
        ],
      ),
    ],
  );
}

List<String> _texts(Project project) => [
  for (final layer in project.currentFrame.layers.whereType<TextLayer>())
    layer.text,
];

List<String> _photos(Project project) => [
  for (final layer in project.currentFrame.layers.whereType<ImageLayer>())
    layer.assetPath,
];

/// Picks the same photo every time, without a system picker. There is no file
/// behind it, so the editor shows its placeholder.
class _OnePhoto implements ImageImportService {
  static const path = '/fake/photo.png';

  @override
  Future<List<String>> recoverLostPick({int? limit}) async => const [];

  @override
  Future<String?> pickFromGallery() async => path;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The two ways to start a project with photos on Home.
enum _Flow {
  photo('Open a photo'),
  grid('Photo Grid');

  const _Flow(this.label);

  final String label;
}

/// A gallery that stays open until the test answers it. Like the real service
/// it answers a second call at once, with nothing.
///
/// With [lost] the first question for lost photos stays open as well, until
/// [lostDone]. Without it nothing was lost. The later ones get [lostNext].
class _HeldPick implements ImageImportService {
  _HeldPick({bool lost = false}) {
    if (!lost) lostDone(const []);
  }

  final _answer = Completer<List<String>>();
  final _lost = Completer<List<String>>();
  List<String> lostNext = const [];
  int lostAsked = 0;

  /// How often photos were asked for.
  int asked = 0;

  void done(List<String> paths) => _answer.complete(paths);

  void fail() => _answer.completeError(
    const FileSystemException('No space left on device'),
  );

  void lostDone(List<String> paths) => _lost.complete(paths);

  @override
  Future<List<String>> recoverLostPick({int? limit}) async =>
      ++lostAsked == 1 ? await _lost.future : lostNext;

  @override
  Future<List<String>> pickMultipleFromGallery({int? limit}) async =>
      ++asked == 1 ? await _answer.future : const [];

  @override
  Future<String?> pickFromGallery() async =>
      (await pickMultipleFromGallery()).firstOrNull;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The real repository, with a hold on saves and loads and a count of the calls
/// doing I/O. Its own retries go through no call: [TestDisk] counts those.
class _HoldingRepo extends ProjectRepository {
  _HoldingRepo(Directory dir, TestDisk disk)
    : super(baseDir: dir, writeFile: disk.write);

  /// Every save asked for, in order, also a held one.
  final List<Project> saves = [];

  /// How many loads were asked for.
  int loads = 0;

  /// While set and not completed, calls wait here before they do anything.
  /// Calls on one hold go on in the order they came.
  Completer<void>? saveHold;
  Completer<void>? loadHold;
  Completer<void>? deleteHold;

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

  @override
  Future<void> delete(String id) => _run(deleteHold, () => super.delete(id));
}
