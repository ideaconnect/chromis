import 'dart:async';
import 'dart:io';

import 'package:chromis/features/editor/services/image_import.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

/// `image_picker` has one pending slot for every kind of pick, and a second call
/// while the picker is opening fails with `already_active` (#116). The service
/// asks for one pick at a time.
///
/// It also asks for a pick that was answered while the app was gone (#123).
void main() {
  late _FakePicker picker;
  late ImageImportService imports;

  setUp(() {
    picker = _FakePicker();
    imports = ImageImportService(picker: picker);
  });

  test('while one photo is picked, the picker is not asked again', () async {
    final first = imports.pickFromGallery();
    final second = imports.pickFromGallery();
    final several = imports.pickMultipleFromGallery();

    expect(picker.picks, hasLength(1));
    expect(await second, isNull);
    expect(await several, isEmpty);

    picker.picks.single.complete(const []); // the user cancels
    expect(await first, isNull);
    unawaited(imports.pickFromGallery());
    expect(picker.picks, hasLength(2), reason: 'the picker is closed again');
  });

  test('while several are picked, the picker is not asked again', () async {
    final first = imports.pickMultipleFromGallery();
    final second = imports.pickFromGallery();

    expect(picker.picks, hasLength(1));
    expect(await second, isNull);

    picker.picks.single.complete(const []);
    expect(await first, isEmpty);
    unawaited(imports.pickFromGallery());
    expect(picker.picks, hasLength(2), reason: 'the picker is closed again');
  });

  for (final (name, pick)
      in <(String, Future<Object?> Function(ImageImportService))>[
        ('one photo', (imports) => imports.pickFromGallery()),
        ('several photos', (imports) => imports.pickMultipleFromGallery()),
      ]) {
    test('after a pick of $name that threw, the next one asks the picker again '
        'and its error comes through', () async {
      Matcher failsWith(String code) =>
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));

      final failed = expectLater(pick(imports), failsWith('no_activity'));
      picker.picks.single.completeError(PlatformException(code: 'no_activity'));
      await failed;

      // Also this code: a gallery that cannot be started leaves the plugin
      // answering every later call with it.
      final again = expectLater(pick(imports), failsWith('already_active'));
      expect(picker.picks, hasLength(2));
      picker.picks.last.completeError(
        PlatformException(code: 'already_active'),
      );
      await again;
    });
  }

  group('a lost pick', () {
    late Directory tmp;
    late _TempImports imports;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('chromis_lost');
      imports = _TempImports(tmp, picker);
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    /// What the plugin answers for [names], each a file with its name in it.
    LostDataResponse answer(List<String> names) {
      final files = [
        for (final name in names)
          XFile((File('${tmp.path}/$name')..writeAsStringSync(name)).path),
      ];
      return LostDataResponse(
        file: files.last,
        files: files,
        type: RetrieveType.image,
      );
    }

    for (final (names, limit, expected) in [
      (['a'], null, ['a']),
      (['b', 'c', 'a'], 5, ['b', 'c', 'a']),
      (['f', 'e', 'd', 'c', 'b', 'a'], 5, ['f', 'e', 'd', 'c', 'b']),
    ]) {
      test('of ${names.length}, limit $limit: ${expected.length} stored, in '
          'the order of the answer', () async {
        picker.lost = () async => answer(names);
        final paths = await imports.recoverLostPick(limit: limit);
        expect(paths.map((path) => File(path).readAsStringSync()), expected);
        expect(paths.toSet().intersection(imports.asked.toSet()), isEmpty);
        expect(imports.asked, hasLength(expected.length));
      });
    }

    for (final (name, lost) in <(String, Future<LostDataResponse> Function())>[
      ('an empty answer', () async => LostDataResponse.empty()),
      ('no plugin', () async => throw MissingPluginException()),
      ('a plugin that cannot tell', () async => throw UnimplementedError()),
    ]) {
      test('$name means that nothing was lost', () async {
        picker.lost = lost;
        expect(await imports.recoverLostPick(), isEmpty);
      });
    }

    final error = PlatformException(code: 'no_valid_image_uri');
    for (final (name, lost) in <(String, Future<LostDataResponse> Function())>[
      // As the Android plugin sends it: next to an empty list.
      (
        'that the plugin kept',
        () async => LostDataResponse(exception: error, files: const []),
      ),
      ('of the question itself', () async => throw error),
    ]) {
      test('an error $name comes through', () async {
        picker.lost = lost;
        await expectLater(imports.recoverLostPick(), throwsA(same(error)));
        expect(imports.asked, isEmpty);
      });
    }

    test('while the question waits, a photo can be picked', () async {
      final lost = Completer<LostDataResponse>();
      picker.lost = () => lost.future;
      final recovered = imports.recoverLostPick();
      final picked = imports.pickFromGallery();
      expect(picker.picks, hasLength(1));

      picker.picks.single.complete(answer(['picked']).files!);
      expect(File((await picked)!).readAsStringSync(), 'picked');
      lost.complete(answer(['lost']));
      expect(File((await recovered).single).readAsStringSync(), 'lost');
    });
  });
}

/// Stores into a temp directory instead of the app documents directory.
class _TempImports extends ImageImportService {
  _TempImports(this.dir, ImagePicker picker) : super(picker: picker);

  final Directory dir;

  /// The files it was asked to store.
  final asked = <String>[];

  @override
  Future<String> storeXFile(XFile file) async {
    asked.add(file.path);
    final dest = '${dir.path}/img_${asked.length}.jpg';
    return (await File(file.path).copy(dest)).path;
  }
}

/// Stands in for the system picker. Each pick stays open until the test answers
/// it, with no files for a cancelled one.
class _FakePicker implements ImagePicker {
  final picks = <Completer<List<XFile>>>[];

  /// The answer to [retrieveLostData].
  late Future<LostDataResponse> Function() lost;

  @override
  Future<LostDataResponse> retrieveLostData() => lost();

  Future<List<XFile>> _open() {
    final pick = Completer<List<XFile>>();
    picks.add(pick);
    return pick.future;
  }

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async => (await _open()).firstOrNull;

  @override
  Future<List<XFile>> pickMultiImage({
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    int? limit,
    bool requestFullMetadata = true,
  }) => _open();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
