import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chromis/core/models/frame.dart';
import 'package:chromis/core/models/grid.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/models/project.dart';
import 'package:chromis/features/home/project_repository.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_disk.dart';

/// Persistence contract for [ProjectRepository]: manifests round-trip through
/// disk, corrupt manifests are quarantined rather than crashing the list (and
/// un-quarantined once they parse again), a duplicate re-ids the document while
/// sharing its photos but OWNING its masks, and the orphan sweep only reclaims
/// unreferenced assets - reading quarantined manifests rather than giving up on
/// them. Writes of one project queue, and a load or a delete waits for them. A
/// project that could not be written waits in memory, where every read finds it,
/// and is tried again (#114). All paths use a per-test temp dir, dart:io only.
void main() {
  // Layers construct dart:ui values (Color/Offset/Rect) as defaults.
  TestWidgetsFlutterBinding.ensureInitialized();

  /// A temp dir that is torn down after the current test.
  Directory freshTemp() {
    final dir = Directory.systemTemp.createTempSync('project_repo_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    return dir;
  }

  /// `<base>/projects` - the dir the repo reads/writes; created up front so a
  /// test can drop hand-written (corrupt) manifests before any save().
  Directory projectsDirOf(Directory base) =>
      Directory('${base.path}/projects')..createSync(recursive: true);

  Project buildProject({
    required String id,
    String name = 'Sample',
    DateTime? createdAt,
    DateTime? updatedAt,
    int currentFrameIndex = 0,
    List<Frame>? frames,
  }) {
    return Project(
      id: id,
      name: name,
      canvasWidth: 800,
      canvasHeight: 600,
      currentFrameIndex: currentFrameIndex,
      fps: 12,
      createdAt: createdAt,
      updatedAt: updatedAt,
      frames:
          frames ??
          [
            Frame(
              id: '${id}_f0',
              layers: [
                ImageLayer(
                  id: '${id}_l0',
                  name: 'Photo',
                  assetPath: '/assets/img_$id.png',
                  maskPath: '/assets/mask_$id.png',
                  transform: const LayerTransform(
                    position: Offset(120, 90),
                    scale: 1.5,
                    rotation: 0.25,
                  ),
                ),
                TextLayer(
                  id: '${id}_l1',
                  name: 'Caption',
                  text: 'Hi',
                  fontFamily: 'Manrope',
                ),
              ],
            ),
          ],
    );
  }

  test('save then load round-trips an equal project', () async {
    final repo = ProjectRepository(baseDir: freshTemp());
    final project = buildProject(
      id: 'p1',
      name: 'Round trip',
      createdAt: DateTime.utc(2026, 1, 2, 3, 4, 5, 6, 7),
      updatedAt: DateTime.utc(2026, 2, 3, 4, 5, 6, 7, 8),
    );

    await repo.save(project);
    final loaded = await repo.load('p1');

    // Project.== compares every field incl. nested frames/layers.
    expect(loaded, equals(project));
  });

  test('load(missingId) returns null', () async {
    final repo = ProjectRepository(baseDir: freshTemp());
    expect(await repo.load('does-not-exist'), isNull);
  });

  test('list() returns projects most-recently-updated first', () async {
    final repo = ProjectRepository(baseDir: freshTemp());
    // pA has no updatedAt: its sort key falls back to createdAt.
    final pA = buildProject(id: 'a', createdAt: DateTime.utc(2026, 5, 15));
    final pB = buildProject(
      id: 'b',
      createdAt: DateTime.utc(2026, 1, 10),
      updatedAt: DateTime.utc(2026, 6, 20),
    );
    final pC = buildProject(id: 'c', updatedAt: DateTime.utc(2026, 2, 12));
    // Save out of order to prove list() sorts rather than echoing disk order.
    await repo.save(pB);
    await repo.save(pA);
    await repo.save(pC);

    final ids = (await repo.list()).map((p) => p.id).toList();

    // Keys: B=Jun, A=May(createdAt fallback), C=Feb → descending.
    expect(ids, ['b', 'a', 'c']);
  });

  test('list() sort key is monotonically non-increasing', () async {
    final repo = ProjectRepository(baseDir: freshTemp());
    for (var i = 0; i < 5; i++) {
      await repo.save(
        buildProject(id: 'p$i', updatedAt: DateTime.utc(2026, 1, 1 + i)),
      );
    }
    final listed = await repo.list();
    for (var i = 1; i < listed.length; i++) {
      final prev = listed[i - 1].updatedAt!;
      final cur = listed[i].updatedAt!;
      expect(prev.isAfter(cur) || prev.isAtSameMomentAs(cur), isTrue);
    }
  });

  test(
    'a corrupt manifest is quarantined to .json.corrupt and skipped',
    () async {
      final base = freshTemp();
      final repo = ProjectRepository(baseDir: base);
      await repo.save(
        buildProject(id: 'good', updatedAt: DateTime.utc(2026, 1, 9)),
      );

      final dir = projectsDirOf(base);
      final corrupt = File('${dir.path}/broken.json')
        ..writeAsStringSync('{ this is : not json');

      final listed = await repo.list();

      // The good project is returned; the corrupt one never crashes list().
      expect(listed.map((p) => p.id), ['good']);
      // Quarantined: original renamed aside so it stops shadowing its id.
      expect(corrupt.existsSync(), isFalse);
      expect(File('${dir.path}/broken.json.corrupt').existsSync(), isTrue);
    },
  );

  test('duplicate() re-ids the document and shares asset/mask paths', () async {
    final repo = ProjectRepository(baseDir: freshTemp());
    final source = buildProject(
      id: 'src',
      name: 'Doodle',
      frames: [
        const Frame(
          id: 'src_f0',
          layers: [
            ImageLayer(
              id: 'src_l0',
              name: 'Photo',
              assetPath: '/assets/img_shared.png',
              maskPath: '/assets/mask_shared.png',
            ),
          ],
        ),
        const Frame(
          id: 'src_f1',
          layers: [
            TextLayer(
              id: 'src_l1',
              name: 'Caption',
              text: 'Hi',
              fontFamily: 'Manrope',
            ),
          ],
        ),
      ],
    );
    await repo.save(source);

    final now = DateTime.utc(2026, 7, 22, 12);
    final copy = await repo.duplicate('src', now: now);

    expect(copy, isNotNull);
    final c = copy!;
    // Fresh project id derived from `now`; name gets the " copy" suffix.
    expect(c.id, 'sm_${now.microsecondsSinceEpoch}');
    expect(c.id, isNot('src'));
    expect(c.name, 'Doodle copy');

    // Fresh frame ids, positionally derived from the new project id.
    expect(c.frames.map((f) => f.id), ['${c.id}_f0', '${c.id}_f1']);
    // Fresh layer ids, sequential across all frames (shared counter).
    final img = c.frames[0].layers[0] as ImageLayer;
    final txt = c.frames[1].layers[0] as TextLayer;
    expect(img.id, '${c.id}_l0');
    expect(txt.id, '${c.id}_l1');
    expect({img.id, txt.id}.intersection({'src_l0', 'src_l1'}), isEmpty);

    // The photo is shared verbatim - never renamed or re-copied.
    expect(img.assetPath, '/assets/img_shared.png');
    // The mask path here points at a file that does not exist, so there is
    // nothing to copy and the path is shared. See the mask-copy test below for
    // the real-file case, which is the one that matters.
    expect(img.maskPath, '/assets/mask_shared.png');

    // Document settings survive the copy. duplicate() used to re-list the
    // Project fields by hand and silently dropped these, so duplicating an
    // 800x600 12fps project handed back a 512x512 8fps one.
    expect(c.canvasWidth, 800);
    expect(c.canvasHeight, 600);
    expect(c.fps, 12);

    // The copy is persisted, not just returned.
    expect(await repo.load(c.id), equals(c));
  });

  test('duplicate() gives the copy its own mask file', () async {
    // The bug this pins: masks used to be shared like photos, but the editor's
    // in-session mask GC only sees the OPEN document and its undo stacks. One
    // erase stroke in either copy superseded the shared PNG and deleted it out
    // from under the other project, whose cut-out then silently came back.
    final base = freshTemp();
    final repo = ProjectRepository(baseDir: base);
    final assets = Directory('${base.path}/projects/assets')
      ..createSync(recursive: true);
    final mask = File('${assets.path}/mask_src_l0_1.png')
      ..writeAsBytesSync([1, 2, 3, 4]);

    await repo.save(
      buildProject(
        id: 'src',
        frames: [
          Frame(
            id: 'src_f0',
            layers: [
              ImageLayer(
                id: 'src_l0',
                name: 'Photo',
                assetPath: '${assets.path}/img_shared.png',
                maskPath: mask.path,
              ),
            ],
          ),
        ],
      ),
    );

    final copy = await repo.duplicate('src');
    final copied = copy!.frames[0].layers[0] as ImageLayer;

    expect(
      copied.maskPath,
      isNot(mask.path),
      reason: 'the copy must not share the mask file',
    );
    expect(File(copied.maskPath!).existsSync(), isTrue);
    expect(File(copied.maskPath!).readAsBytesSync(), [1, 2, 3, 4]);
    // Still named `mask_*`, so the orphan sweep recognises and refcounts it.
    expect(copied.maskPath, contains('/mask_'));
    // The source keeps its own file, untouched.
    expect(mask.existsSync(), isTrue);
    // The photo is still shared - only masks are copied.
    expect(copied.assetPath, '${assets.path}/img_shared.png');

    // Deleting one project must not reclaim the other's mask.
    await repo.delete('src');
    expect(
      File(copied.maskPath!).existsSync(),
      isTrue,
      reason: "the copy's mask must survive deleting the source",
    );
  });

  test('duplicate() carries the Photo Grid and its cell assignments', () async {
    final repo = ProjectRepository(baseDir: freshTemp());
    final grid = GridSpec(
      root: GridSplit(
        GridAxis.columns,
        [1, 1],
        const [GridLeaf('a'), GridLeaf('b')],
      ).withCanonicalIds(),
      borderWidth: 24,
    );
    await repo.save(
      buildProject(
        id: 'src',
        frames: const [
          Frame(
            id: 'src_f0',
            layers: [
              ImageLayer(
                id: 'src_l0',
                name: 'Photo',
                assetPath: '/assets/img_a.png',
                cellId: 'c1',
              ),
            ],
          ),
        ],
      ).copyWith(grid: grid),
    );

    final copy = await repo.duplicate('src', now: DateTime.utc(2026, 7, 24));
    expect(copy!.grid, grid);
    // Re-ided layers keep the cell they were assigned to.
    expect(copy.frames.first.layers.single.cellId, 'c1');
    expect(await repo.load(copy.id), equals(copy));
  });

  test('duplicate() of a missing source returns null', () async {
    final repo = ProjectRepository(baseDir: freshTemp());
    expect(await repo.duplicate('nope'), isNull);
  });

  test('duplicate() of a corrupt source returns null', () async {
    final base = freshTemp();
    final repo = ProjectRepository(baseDir: base);
    final dir = projectsDirOf(base);
    File('${dir.path}/rotten.json').writeAsStringSync('not json at all');

    expect(await repo.duplicate('rotten'), isNull);
  });

  test('delete() removes the manifest file', () async {
    final base = freshTemp();
    final repo = ProjectRepository(baseDir: base);
    await repo.save(buildProject(id: 'gone'));
    final file = File('${projectsDirOf(base).path}/gone.json');
    expect(file.existsSync(), isTrue);

    await repo.delete('gone');

    expect(file.existsSync(), isFalse);
    expect(await repo.load('gone'), isNull);
  });

  test(
    'sweepOrphanAssets deletes only unreferenced img_/mask_ files',
    () async {
      final base = freshTemp();
      final repo = ProjectRepository(baseDir: base);
      final assets = Directory('${base.path}/projects/assets')
        ..createSync(recursive: true);

      final imgRef = File('${assets.path}/img_ref.png')..writeAsBytesSync([1]);
      final maskRef = File('${assets.path}/mask_ref.png')
        ..writeAsBytesSync([1]);
      final imgOrphan = File('${assets.path}/img_orphan.png')
        ..writeAsBytesSync([1]);
      final maskOrphan = File('${assets.path}/mask_orphan.png')
        ..writeAsBytesSync([1]);
      // Neither img_ nor mask_ prefixed → not sweepable regardless of refs.
      final other = File('${assets.path}/thumb_orphan.png')
        ..writeAsBytesSync([1]);

      await repo.save(
        Project(
          id: 'owner',
          name: 'Owner',
          createdAt: DateTime.utc(2026, 1, 5),
          updatedAt: DateTime.utc(2026, 1, 5),
          frames: [
            Frame(
              id: 'owner_f0',
              layers: [
                ImageLayer(
                  id: 'owner_l0',
                  name: 'Photo',
                  assetPath: imgRef.path,
                  maskPath: maskRef.path,
                ),
              ],
            ),
          ],
        ),
      );

      final deleted = await repo.sweepOrphanAssets(minAge: Duration.zero);

      expect(deleted, 2);
      expect(imgRef.existsSync(), isTrue);
      expect(maskRef.existsSync(), isTrue);
      expect(other.existsSync(), isTrue);
      expect(imgOrphan.existsSync(), isFalse);
      expect(maskOrphan.existsSync(), isFalse);
    },
  );

  test('sweepOrphanAssets keeps files younger than minAge', () async {
    final base = freshTemp();
    final repo = ProjectRepository(baseDir: base);
    final assets = Directory('${base.path}/projects/assets')
      ..createSync(recursive: true);
    final young = File('${assets.path}/img_young.png')..writeAsBytesSync([1]);

    // Just-created orphan is inside the min-age window → kept.
    final deleted = await repo.sweepOrphanAssets(
      minAge: const Duration(hours: 1),
    );

    expect(deleted, 0);
    expect(young.existsSync(), isTrue);
  });

  test('sweepOrphanAssets aborts when a manifest is unparseable', () async {
    final base = freshTemp();
    final repo = ProjectRepository(baseDir: base);
    final dir = projectsDirOf(base);
    final assets = Directory('${dir.path}/assets')..createSync(recursive: true);
    final orphan = File('${assets.path}/img_orphan.png')..writeAsBytesSync([1]);
    File('${dir.path}/bad.json').writeAsStringSync('{ broken');

    final deleted = await repo.sweepOrphanAssets(minAge: Duration.zero);

    // A corrupt manifest's references are invisible - deleting would be unsafe.
    expect(deleted, 0);
    expect(orphan.existsSync(), isTrue);
  });

  test(
    'sweepOrphanAssets aborts on a quarantine whose bytes are not JSON',
    () async {
      final base = freshTemp();
      final repo = ProjectRepository(baseDir: base);
      final dir = projectsDirOf(base);
      final assets = Directory('${dir.path}/assets')
        ..createSync(recursive: true);
      final orphan = File('${assets.path}/mask_orphan.png')
        ..writeAsBytesSync([1]);
      File('${dir.path}/old.json.corrupt').writeAsStringSync('irrelevant');

      final deleted = await repo.sweepOrphanAssets(minAge: Duration.zero);

      expect(deleted, 0);
      expect(orphan.existsSync(), isTrue);
    },
  );

  test(
    'sweepOrphanAssets reads a quarantine that is still valid JSON',
    () async {
      // The common quarantine is a SCHEMA rejection, not unreadable bytes. Those
      // used to abort the sweep on sight, which made both callers - cold launch
      // and project delete - permanent no-ops for the life of the install: the
      // app stopped reclaiming anything and "delete projects to free space"
      // quietly did nothing.
      final base = freshTemp();
      final repo = ProjectRepository(baseDir: base);
      final dir = projectsDirOf(base);
      final assets = Directory('${dir.path}/assets')
        ..createSync(recursive: true);
      final stillUsed = File('${assets.path}/img_quarantined.png')
        ..writeAsBytesSync([1]);
      final orphan = File('${assets.path}/img_orphan.png')
        ..writeAsBytesSync([1]);
      // Valid JSON, unreadable as a Project (schema from another version).
      File('${dir.path}/old.json.corrupt').writeAsStringSync(
        '{"schemaVersion":99,"frames":[{"layers":[{"assetPath":'
        '"${stillUsed.path.replaceAll(r'\', r'\\')}"}]}]}',
      );

      final deleted = await repo.sweepOrphanAssets(minAge: Duration.zero);

      expect(deleted, 1, reason: 'the sweep should run, not abort');
      expect(
        stillUsed.existsSync(),
        isTrue,
        reason: "the quarantined manifest's references still count",
      );
      expect(orphan.existsSync(), isFalse);
    },
  );

  test('list() un-quarantines a manifest that parses again', () async {
    // The rename is one-way, so a manifest quarantined by a downgrade (or by a
    // build that could not read its schema) never came back on its own.
    final base = freshTemp();
    final repo = ProjectRepository(baseDir: base);
    final dir = projectsDirOf(base);
    final project = buildProject(id: 'recovered', name: 'Back');
    File(
      '${dir.path}/recovered.json.corrupt',
    ).writeAsStringSync(jsonEncode(project.toJson()));

    final listed = await repo.list();

    expect(listed.map((p) => p.id), contains('recovered'));
    expect(File('${dir.path}/recovered.json').existsSync(), isTrue);
    expect(File('${dir.path}/recovered.json.corrupt').existsSync(), isFalse);
  });

  group('while a write of the same project is in flight', () {
    test('a second save waits for it, and the later one wins', () async {
      final base = freshTemp();
      final repo = ProjectRepository(baseDir: base);

      // Both write `p.json.tmp`: overlapping, one renamed it away from under
      // the other.
      await Future.wait([
        repo.save(buildProject(id: 'p', name: 'first')),
        repo.save(buildProject(id: 'p', name: 'second')),
      ]);

      expect((await repo.load('p'))?.name, 'second');
      expect(
        projectsDirOf(base).listSync().map((e) => e.uri.pathSegments.last),
        ['p.json'],
      );
    });

    test('load() returns what it writes', () async {
      final repo = ProjectRepository(baseDir: freshTemp());
      await repo.save(buildProject(id: 'p', name: 'old'));

      final write = repo.save(buildProject(id: 'p', name: 'new'));
      final loaded = await repo.load('p');
      await write;

      expect(loaded?.name, 'new');
    });

    test(
      'a save that fails tells its caller, and the next one lands',
      () async {
        final repo = ProjectRepository(baseDir: freshTemp());
        final unwritable = buildProject(
          id: 'p',
          frames: const [
            Frame(
              id: 'p_f0',
              layers: [
                TextLayer(
                  id: 'p_l0',
                  name: 'Caption',
                  text: 'Hi',
                  fontFamily: 'Manrope',
                  // JSON has no NaN.
                  transform: LayerTransform(position: Offset(double.nan, 0)),
                ),
              ],
            ),
          ],
        );

        final failed = expectLater(
          repo.save(unwritable),
          throwsA(isA<JsonUnsupportedObjectError>()),
        );
        await repo.save(buildProject(id: 'p', name: 'good'));
        await failed;

        expect((await repo.load('p'))?.name, 'good');
      },
    );

    test('delete() waits for it, so the project stays deleted', () async {
      final base = freshTemp();
      final repo = ProjectRepository(baseDir: base);
      await repo.save(buildProject(id: 'p', name: 'old'));

      await Future.wait([
        repo.save(buildProject(id: 'p', name: 'new')),
        repo.delete('p'),
      ]);

      expect(await repo.load('p'), isNull);
      expect(projectsDirOf(base).listSync(), isEmpty);
    });
  });

  group('after a write that failed', () {
    const retryDelay = Duration(milliseconds: 20);

    /// Several tries later.
    Future<void> pastRetries() => Future<void>.delayed(retryDelay * 8);

    late Directory base;
    late TestDisk disk;
    setUp(() {
      base = freshTemp();
      disk = TestDisk();
    });

    ProjectRepository repoOnDisk({Duration retry = retryDelay}) =>
        ProjectRepository(
          baseDir: base,
          writeFile: disk.write,
          retryDelay: retry,
        );

    /// Saves [project] on a full disk.
    Future<void> saveUnwritten(ProjectRepository repo, Project project) async {
      disk.full = true;
      await expectLater(
        repo.save(project),
        throwsA(isA<FileSystemException>()),
      );
    }

    /// A photo and a mask that [id] uses, both on disk.
    (Project, List<File>) withAssets(String id) {
      final assets = Directory('${projectsDirOf(base).path}/assets')
        ..createSync();
      final files = [
        for (final kind in ['img', 'mask'])
          File('${assets.path}/${kind}_$id.png')..writeAsBytesSync([1]),
      ];
      final project = buildProject(
        id: id,
        frames: [
          Frame(
            id: '${id}_f0',
            layers: [
              ImageLayer(
                id: '${id}_l0',
                name: 'Photo',
                assetPath: files.first.path,
                maskPath: files.last.path,
              ),
            ],
          ),
        ],
      );
      return (project, files);
    }

    test('a newer save that is being written when the next try is due is the '
        'only one that lands', () async {
      final repo = repoOnDisk();
      await saveUnwritten(repo, buildProject(id: 'p', name: 'old'));

      disk.full = false;
      final hold = disk.hold = Completer<void>();
      final newer = repo.save(buildProject(id: 'p', name: 'new'));
      final loaded = repo.load('p');
      await pastRetries();
      expect(disk.landed, isEmpty, reason: 'held');
      hold.complete();
      await newer;
      await pastRetries();

      expect(disk.landed.map((p) => p.name), ['new']);
      expect((await repo.load('p'))?.name, 'new');
      expect((await loaded)?.name, 'new', reason: 'it waits for the write');
    });

    test('delete() during a save that then fails leaves nothing', () async {
      final repo = repoOnDisk();
      await repo.save(buildProject(id: 'p', name: 'old'));
      disk.landed.clear();

      final hold = disk.hold = Completer<void>();
      final failed = expectLater(
        repo.save(buildProject(id: 'p', name: 'new')),
        throwsA(isA<FileSystemException>()),
      );
      final deleted = repo.delete('p');
      disk.full = true;
      hold.complete();
      await failed;
      await deleted;
      disk.full = false;
      await pastRetries();

      expect(await repo.load('p'), isNull);
      expect(await repo.list(), isEmpty);
      expect(disk.landed, isEmpty);
    });

    test('delete() leaves nothing either when an older try is due during that '
        'save', () async {
      final repo = repoOnDisk();
      await saveUnwritten(repo, buildProject(id: 'p', name: 'old'));

      final hold = disk.hold = Completer<void>();
      final failed = expectLater(
        repo.save(buildProject(id: 'p', name: 'new')),
        throwsA(isA<FileSystemException>()),
      );
      final deleted = repo.delete('p');
      await pastRetries(); // queued behind the save, as delete() is
      hold.complete();
      await failed;
      disk.full = false;
      await deleted;
      await pastRetries();

      expect(await repo.load('p'), isNull);
      expect(disk.landed, isEmpty);
    });

    test('the sweep keeps the photo and the mask of the project that waits, '
        'until it is deleted', () async {
      final repo = repoOnDisk(retry: const Duration(minutes: 1));
      final (project, files) = withAssets('p');
      await saveUnwritten(repo, project);

      expect(await repo.sweepOrphanAssets(minAge: Duration.zero), 0);
      expect(files.map((f) => f.existsSync()), [true, true]);

      await repo.delete('p');
      expect(await repo.sweepOrphanAssets(minAge: Duration.zero), 2);
      expect(files.map((f) => f.existsSync()), [false, false]);
    });

    test(
      'a duplicate() that could not be written does not appear later',
      () async {
        final repo = repoOnDisk();
        await repo.save(buildProject(id: 'src'));

        disk.full = true;
        for (var tap = 0; tap < 3; tap++) {
          await expectLater(
            repo.duplicate('src', now: DateTime.utc(2026, 7, 22, 12, tap)),
            throwsA(isA<FileSystemException>()),
          );
        }
        disk.full = false;
        await pastRetries();

        expect((await repo.list()).map((p) => p.id), ['src']);
        expect(disk.landed.map((p) => p.id), ['src']);
      },
    );

    test('duplicate() copies the edits that are not on disk yet', () async {
      final repo = repoOnDisk(retry: const Duration(minutes: 1));
      await repo.save(buildProject(id: 'src', name: 'old'));
      await saveUnwritten(repo, buildProject(id: 'src', name: 'new'));

      disk.full = false;
      final copy = await repo.duplicate('src');

      expect(copy?.name, 'new copy');
      expect(disk.landed.last, copy);
      await repo.delete('src'); // or its next try outlives the test
    });

    test('list() has the edits of a try that lands while it reads', () async {
      // The write that lands leaves the file alone, so list() finds the old
      // version there, as it does when it read the file a moment earlier.
      final repo = ProjectRepository(
        baseDir: base,
        writeFile: (_, _) async {
          if (disk.full) throw const FileSystemException('disk full');
        },
      );
      File('${projectsDirOf(base).path}/p.json').writeAsStringSync(
        jsonEncode(buildProject(id: 'p', name: 'old').toJson()),
      );
      await saveUnwritten(repo, buildProject(id: 'p', name: 'new'));

      disk.full = false;
      final listing = repo.list();
      var read = false;
      unawaited(listing.whenComplete(() => read = true));
      await repo.save(buildProject(id: 'p', name: 'new'));
      expect(read, isFalse, reason: 'it landed during the reading');

      expect((await listing).single.name, 'new');
    });
  });
}
