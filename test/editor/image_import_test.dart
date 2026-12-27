import 'dart:async';

import 'package:chromis/features/editor/services/image_import.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

/// `image_picker` has one pending slot for every kind of pick, and a second call
/// while the picker is opening fails with `already_active` (#116). The service
/// asks for one pick at a time.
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
}

/// Stands in for the system picker. Each pick stays open until the test answers
/// it, with no files for a cancelled one.
class _FakePicker implements ImagePicker {
  final picks = <Completer<List<XFile>>>[];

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
