import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:chromis/features/segmentation/engines/bundled/bundled_segmentation_engine.dart';
import 'package:chromis/features/segmentation/engines/bundled/mask_tensor.dart';
import 'package:chromis/features/segmentation/engines/bundled/segmenter.dart';
import 'package:chromis/features/segmentation/segmentation_engine.dart';
import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/services.dart' show CachingAssetBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import '../support/turned_webp.dart';

/// Host tests for [BundledSegmentationEngine]: only [Segmenter.infer] touches
/// the native runtime, so every other step - decode, squash-resize, normalized
/// RGB extraction, the isolate hops, the typed error contract, and the
/// source-size mask - runs here with a faked [Segmenter] and no plugin.
void main() {
  const n = 320 * 320; // model resolution, size*size

  // ImageNet recipe used by u2netpConfig: ((normalized) - mean) / std, as
  // test/segmentation/mask_tensor_test.dart's own `recipe` helper computes it.
  double recipe(double normalized, int channel) =>
      (normalized - u2netpConfig.mean[channel]) / u2netpConfig.std[channel];

  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('bundled_seg_test_');
  });

  tearDown(() {
    tempDir.deleteSync(recursive: true);
  });

  File writeSolidPng(String name, int width, int height, int r, int g, int b) {
    final image = img.Image(width: width, height: height);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        image.setPixelRgb(x, y, r, g, b);
      }
    }
    final file = File('${tempDir.path}/$name');
    file.writeAsBytesSync(img.encodePng(image));
    return file;
  }

  File writeTwoToneRowsPng(String name, int width, int height, int splitRow) {
    final image = img.Image(width: width, height: height);
    for (var y = 0; y < height; y++) {
      final isTop = y < splitRow;
      for (var x = 0; x < width; x++) {
        if (isTop) {
          image.setPixelRgb(x, y, 255, 0, 0);
        } else {
          image.setPixelRgb(x, y, 0, 0, 255);
        }
      }
    }
    final file = File('${tempDir.path}/$name');
    file.writeAsBytesSync(img.encodePng(image));
    return file;
  }

  File write16BitSolidPng(
    String name,
    int width,
    int height,
    int r,
    int g,
    int b,
  ) {
    final image = img.Image(
      width: width,
      height: height,
      format: img.Format.uint16,
    );
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        image.setPixelRgb(x, y, r, g, b);
      }
    }
    final bytes = img.encodePng(image);
    // Precondition: the file really is written as a 16-bit PNG, so the case
    // cannot quietly run on 8 bits.
    final decoded = img.decodePng(bytes);
    expect(decoded, isNotNull);
    expect(decoded!.format, img.Format.uint16);
    final file = File('${tempDir.path}/$name');
    file.writeAsBytesSync(bytes);
    return file;
  }

  /// Columns one pixel wide, even black and odd white. Only a resize that
  /// counts every pixel turns them into grey.
  File writeStripesPng(String name, int side) {
    final image = img.Image(width: side, height: side);
    for (final p in image) {
      final v = p.x.isEven ? 0 : 255;
      p
        ..r = v
        ..g = v
        ..b = v;
    }
    return File('${tempDir.path}/$name')
      ..writeAsBytesSync(img.encodePng(image));
  }

  File writeGreyPng(String name, int width, int height, int grey) {
    final image = img.Image(width: width, height: height, numChannels: 1);
    for (final p in image) {
      p.r = grey;
    }
    final bytes = img.encodePng(image);
    // Precondition: the file really has one channel.
    expect(img.decodePng(bytes)!.numChannels, 1);
    return File('${tempDir.path}/$name')..writeAsBytesSync(bytes);
  }

  File turnedPhoto() =>
      File('${tempDir.path}/turned.webp')
        ..writeAsBytesSync(turnedRedOverBlueWebP());

  /// The 8-bit values that plane [channel] was packed from, without the three
  /// columns at each side, where the resize filter is cut off.
  List<int> innerBytes(Float32List tensor, int channel) => [
    for (var y = 0; y < 320; y++)
      for (var x = 3; x < 317; x++)
        ((tensor[channel * n + y * 320 + x] * u2netpConfig.std[channel] +
                    u2netpConfig.mean[channel]) *
                255)
            .round(),
  ];

  Float32List uniformOutput(double value) =>
      Float32List(n)..fillRange(0, n, value);

  Float32List columnStepOutput(int threshold) {
    final out = Float32List(n);
    for (var y = 0; y < 320; y++) {
      for (var x = 0; x < 320; x++) {
        out[y * 320 + x] = x < threshold ? 1.0 : 0.0;
      }
    }
    return out;
  }

  // The one engine-isAvailable() seam: a bundle that answers a chosen set of
  // keys and throws FlutterError for any other.
  CachingAssetBundle fakeBundle(Set<String> availableKeys) =>
      _FakeAssetBundle(availableKeys);

  CachingAssetBundle availableBundle() => fakeBundle({u2netpConfig.assetPath});

  group('segment', () {
    test(
      '1: infers at the model shape and returns a mask at the source size',
      () async {
        final file = writeSolidPng('photo.png', 40, 80, 128, 128, 128);
        final segmenter = _RecordingSegmenter(uniformOutput(0.8));
        final factory = _RecordingFactory(segmenter);
        final engine = BundledSegmentationEngine(
          segmenterFactory: factory.call,
          bundle: availableBundle(),
        );

        final result = await engine.segment(
          SegmentationRequest(imagePath: file.path),
        );

        expect(segmenter.shapes, [
          [1, 3, 320, 320],
        ]);
        expect(segmenter.inputs.single.length, 3 * 320 * 320);
        expect(result.mask.width, 40);
        expect(result.mask.height, 80);
        expect(result.engineId, 'bundled');
      },
    );

    test('2: channel order and normalization (solid red, 8-bit)', () async {
      final file = writeSolidPng('red.png', 40, 80, 255, 0, 0);
      final segmenter = _RecordingSegmenter(uniformOutput(0.8));
      final factory = _RecordingFactory(segmenter);
      final engine = BundledSegmentationEngine(
        segmenterFactory: factory.call,
        bundle: availableBundle(),
      );

      await engine.segment(SegmentationRequest(imagePath: file.path));

      final tensor = segmenter.inputs.single;
      expect(
        tensor.sublist(0, n),
        everyElement(closeTo(recipe(1.0, 0), 1e-3)),
        reason: 'R plane',
      );
      expect(
        tensor.sublist(n, 2 * n),
        everyElement(closeTo(recipe(0.0, 1), 1e-3)),
        reason: 'G plane',
      );
      expect(
        tensor.sublist(2 * n, 3 * n),
        everyElement(closeTo(recipe(0.0, 2), 1e-3)),
        reason: 'B plane',
      );
    });

    test('2b: squash resize (both dims given, aspect dropped)', () async {
      // 40x80 source: rows 0-39 red, rows 40-79 blue. The split falls at
      // dest row 160, and Lanczos reads three source rows to each side of a
      // dest row, so only rows 150-169 mix the two colours.
      final file = writeTwoToneRowsPng('squash.png', 40, 80, 40);
      final segmenter = _RecordingSegmenter(uniformOutput(0.8));
      final factory = _RecordingFactory(segmenter);
      final engine = BundledSegmentationEngine(
        segmenterFactory: factory.call,
        bundle: availableBundle(),
      );

      await engine.segment(SegmentationRequest(imagePath: file.path));

      final tensor = segmenter.inputs.single;
      const rowLen = 320;
      // Every column of rows 0-149 (red) and rows 170-319 (blue) - a
      // sublist of whole rows covers every column, so a letterbox (which
      // would differ by column) could not pass this.
      final rTop = tensor.sublist(0, 150 * rowLen);
      final rBottom = tensor.sublist(170 * rowLen, 320 * rowLen);
      final bTop = tensor.sublist(2 * n, 2 * n + 150 * rowLen);
      final bBottom = tensor.sublist(2 * n + 170 * rowLen, 3 * n);

      expect(
        rTop,
        everyElement(closeTo(recipe(1.0, 0), 1e-3)),
        reason: 'R top (red)',
      );
      expect(
        bTop,
        everyElement(closeTo(recipe(0.0, 2), 1e-3)),
        reason: 'B top (red)',
      );
      expect(
        rBottom,
        everyElement(closeTo(recipe(0.0, 0), 1e-3)),
        reason: 'R bottom (blue)',
      );
      expect(
        bBottom,
        everyElement(closeTo(recipe(1.0, 2), 1e-3)),
        reason: 'B bottom (blue)',
      );
    });

    test('2c: 16-bit sources are converted to 8 bits', () async {
      // 64, 128, 192 times 257 - exact uint16 values whose /65535 normalized
      // form equals 64/255, 128/255, 192/255 (65535 == 255*257), so the
      // recipe below is exact, not approximate.
      final file = write16BitSolidPng(
        '16bit.png',
        40,
        80,
        64 * 257,
        128 * 257,
        192 * 257,
      );
      final segmenter = _RecordingSegmenter(uniformOutput(0.8));
      final factory = _RecordingFactory(segmenter);
      final engine = BundledSegmentationEngine(
        segmenterFactory: factory.call,
        bundle: availableBundle(),
      );

      await engine.segment(SegmentationRequest(imagePath: file.path));

      final tensor = segmenter.inputs.single;
      expect(
        tensor.sublist(0, n),
        everyElement(closeTo(recipe(64 / 255, 0), 1e-3)),
        reason: 'R plane',
      );
      expect(
        tensor.sublist(n, 2 * n),
        everyElement(closeTo(recipe(128 / 255, 1), 1e-3)),
        reason: 'G plane',
      );
      expect(
        tensor.sublist(2 * n, 3 * n),
        everyElement(closeTo(recipe(192 / 255, 2), 1e-3)),
        reason: 'B plane',
      );
    });

    Future<Float32List> tensorFor(File file) async {
      final segmenter = _RecordingSegmenter(uniformOutput(0.8));
      final engine = BundledSegmentationEngine(
        segmenterFactory: _RecordingFactory(segmenter).call,
        bundle: availableBundle(),
      );
      await engine.segment(SegmentationRequest(imagePath: file.path));
      return segmenter.inputs.single;
    }

    test('2d: a one-channel grey source fills all three planes', () async {
      final tensor = await tensorFor(writeGreyPng('grey.png', 40, 80, 128));

      for (var channel = 0; channel < 3; channel++) {
        expect(
          tensor.sublist(channel * n, (channel + 1) * n),
          everyElement(closeTo(recipe(128 / 255, channel), 1e-3)),
          reason: 'plane $channel',
        );
      }
    });

    test('2e: one-pixel stripes shrunk by 2 arrive as even grey', () async {
      final tensor = await tensorFor(writeStripesPng('stripes640.png', 640));

      for (var channel = 0; channel < 3; channel++) {
        expect(
          innerBytes(tensor, channel),
          everyElement(anyOf(127, 128)),
          reason: 'plane $channel',
        );
      }
    });

    test('2f: one-pixel stripes shrunk by 1.25 are blended', () async {
      final tensor = await tensorFor(writeStripesPng('stripes400.png', 400));

      // What Lanczos leaves of the stripes. Skipping pixels keeps pure black
      // and white.
      for (var channel = 0; channel < 3; channel++) {
        final values = innerBytes(tensor, channel);
        expect(values.reduce(min), closeTo(99, 1), reason: 'plane $channel');
        expect(values.reduce(max), closeTo(156, 1), reason: 'plane $channel');
      }
    });

    test('2g: a WebP is turned as its EXIF orientation says', () async {
      final tensor = await tensorFor(turnedPhoto());

      // The first and the last row of the red and the blue plane.
      expect(
        tensor.sublist(0, 320),
        everyElement(closeTo(recipe(1.0, 0), 1e-3)),
        reason: 'R, top row',
      );
      expect(
        tensor.sublist(n - 320, n),
        everyElement(closeTo(recipe(0.0, 0), 1e-3)),
        reason: 'R, bottom row',
      );
      expect(
        tensor.sublist(2 * n, 2 * n + 320),
        everyElement(closeTo(recipe(0.0, 2), 1e-3)),
        reason: 'B, top row',
      );
      expect(
        tensor.sublist(3 * n - 320),
        everyElement(closeTo(recipe(1.0, 2), 1e-3)),
        reason: 'B, bottom row',
      );
    });

    test('3: the model output reaches the source-size mask', () async {
      final file = writeSolidPng('photo.png', 40, 80, 128, 128, 128);
      // High (1.0) where column < 160, low (0.0) otherwise, at every row of
      // the 320x320 model output.
      final segmenter = _RecordingSegmenter(columnStepOutput(160));
      final factory = _RecordingFactory(segmenter);
      final engine = BundledSegmentationEngine(
        segmenterFactory: factory.call,
        bundle: availableBundle(),
      );

      final result = await engine.segment(
        SegmentationRequest(imagePath: file.path),
      );

      final mask = result.mask;
      for (var y = 0; y < mask.height; y++) {
        for (var x = 0; x <= 17; x++) {
          expect(mask.at(x, y), 255, reason: 'x=$x y=$y should be foreground');
        }
        for (var x = 22; x < mask.width; x++) {
          expect(mask.at(x, y), 0, reason: 'x=$x y=$y should be background');
        }
      }
    });

    test('3b: the mask of a turned WebP has the shown size', () async {
      final segmenter = _RecordingSegmenter(columnStepOutput(160));
      final engine = BundledSegmentationEngine(
        segmenterFactory: _RecordingFactory(segmenter).call,
        bundle: availableBundle(),
      );

      final result = await engine.segment(
        SegmentationRequest(imagePath: turnedPhoto().path),
      );

      final mask = result.mask;
      expect(mask.width, 40);
      expect(mask.height, 80);
      for (var y = 0; y < 80; y++) {
        for (var x = 0; x <= 17; x++) {
          expect(mask.at(x, y), 255, reason: 'x=$x y=$y should be foreground');
        }
        for (var x = 22; x < 40; x++) {
          expect(mask.at(x, y), 0, reason: 'x=$x y=$y should be background');
        }
      }
    });

    group('4: errors always surface as a typed SegmentationException', () {
      test('4a: bytes that are not an image', () async {
        final bytes = Uint8List.fromList([1, 2, 3, 4, 5]);
        // Precondition: decodeImage really returns null for these bytes, so
        // the case reaches the engine's own null branch and not a decoder's
        // own throw.
        expect(img.decodeImage(bytes), isNull);
        final file = File('${tempDir.path}/not_an_image.bin')
          ..writeAsBytesSync(bytes);
        final segmenter = _RecordingSegmenter(uniformOutput(0.8));
        final engine = BundledSegmentationEngine(
          segmenterFactory: _RecordingFactory(segmenter).call,
          bundle: availableBundle(),
        );

        await expectLater(
          engine.segment(SegmentationRequest(imagePath: file.path)),
          throwsA(
            isA<SegmentationException>()
                .having((e) => e.engineId, 'engineId', 'bundled')
                .having((e) => e.message, 'message', 'could not decode image'),
          ),
        );
      });

      test('4b: the segmenter throws', () async {
        final file = writeSolidPng('photo.png', 40, 80, 128, 128, 128);
        final segmenter = _ThrowingSegmenter(StateError('boom'));
        final engine = BundledSegmentationEngine(
          segmenterFactory: (_) async => segmenter,
          bundle: availableBundle(),
        );

        await expectLater(
          engine.segment(SegmentationRequest(imagePath: file.path)),
          throwsA(
            isA<SegmentationException>()
                .having((e) => e.engineId, 'engineId', 'bundled')
                .having((e) => e.message, 'message', contains('boom')),
          ),
        );
      });

      test('4c: the segmenter factory throws', () async {
        final file = writeSolidPng('photo.png', 40, 80, 128, 128, 128);
        final engine = BundledSegmentationEngine(
          segmenterFactory: (_) async =>
              throw StateError('model could not load'),
          bundle: availableBundle(),
        );

        await expectLater(
          engine.segment(SegmentationRequest(imagePath: file.path)),
          throwsA(
            isA<SegmentationException>().having(
              (e) => e.engineId,
              'engineId',
              'bundled',
            ),
          ),
        );
      });

      test('4d: the source path does not exist', () async {
        final segmenter = _RecordingSegmenter(uniformOutput(0.8));
        final engine = BundledSegmentationEngine(
          segmenterFactory: _RecordingFactory(segmenter).call,
          bundle: availableBundle(),
        );

        await expectLater(
          engine.segment(
            SegmentationRequest(
              imagePath: '${tempDir.path}/does_not_exist.png',
            ),
          ),
          throwsA(
            isA<SegmentationException>().having(
              (e) => e.engineId,
              'engineId',
              'bundled',
            ),
          ),
        );
      });
    });

    test('5: the segmenter is created once across two segment calls', () async {
      final file = writeSolidPng('photo.png', 40, 80, 128, 128, 128);
      final segmenter = _RecordingSegmenter(uniformOutput(0.8));
      final factory = _RecordingFactory(segmenter);
      final engine = BundledSegmentationEngine(
        segmenterFactory: factory.call,
        bundle: availableBundle(),
      );

      await engine.segment(SegmentationRequest(imagePath: file.path));
      await engine.segment(SegmentationRequest(imagePath: file.path));

      expect(factory.calls, 1);
      expect(factory.assetPaths, [u2netpConfig.assetPath]);
      expect(segmenter.shapes, hasLength(2));
    });
  });

  group('isAvailable', () {
    test('true when the bundle has the model asset', () async {
      final engine = BundledSegmentationEngine(bundle: availableBundle());
      expect(await engine.isAvailable(), isTrue);
    });

    test('false when loading the asset throws', () async {
      final engine = BundledSegmentationEngine(bundle: fakeBundle(const {}));
      expect(await engine.isAvailable(), isFalse);
    });
  });
}

/// Fake [Segmenter] that records every `infer` call's input and shape and
/// always returns [output].
class _RecordingSegmenter implements Segmenter {
  _RecordingSegmenter(this.output);

  final Float32List output;
  final List<Float32List> inputs = [];
  final List<List<int>> shapes = [];

  @override
  Future<Float32List> infer(Float32List input, List<int> shape) async {
    inputs.add(input);
    shapes.add(List<int>.unmodifiable(shape));
    return output;
  }

  @override
  Future<void> dispose() async {}
}

/// Fake [Segmenter] whose `infer` always throws [error].
class _ThrowingSegmenter implements Segmenter {
  _ThrowingSegmenter(this.error);

  final Object error;

  @override
  Future<Float32List> infer(Float32List input, List<int> shape) async {
    throw error;
  }

  @override
  Future<void> dispose() async {}
}

/// Records how many times the `segmenterFactory` seam was called and with
/// which asset path, then hands back a fixed [Segmenter].
class _RecordingFactory {
  _RecordingFactory(this.segmenter);

  final Segmenter segmenter;
  int calls = 0;
  final List<String> assetPaths = [];

  Future<Segmenter> call(String assetPath) async {
    calls++;
    assetPaths.add(assetPath);
    return segmenter;
  }
}

/// Fake [AssetBundle] for `isAvailable()`: answers [availableKeys] and throws
/// for anything else, as a real bundle does for a missing asset.
class _FakeAssetBundle extends CachingAssetBundle {
  _FakeAssetBundle(this.availableKeys);

  final Set<String> availableKeys;

  @override
  Future<ByteData> load(String key) async {
    if (!availableKeys.contains(key)) {
      throw FlutterError('unexpected asset requested: $key');
    }
    return ByteData(0);
  }
}
