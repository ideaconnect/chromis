import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:chromis/features/segmentation/engines/object/mobile_sam_engine.dart';
import 'package:chromis/features/segmentation/engines/object/ort_graph.dart';
import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/services.dart' show CachingAssetBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import '../support/turned_webp.dart';

/// Host tests for [MobileSamEngine]: every branch around the two ONNX
/// sessions runs here with a faked [OrtGraph] and no native runtime - prompt
/// scaling into SAM's 1024 frame, the low-res mask mapping, single-flight
/// sharing of the encoder and decoder passes, failure eviction/retry, and
/// the in-memory + on-disk embedding cache.
void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('mobile_sam_test_');
  });

  tearDown(() {
    tempDir.deleteSync(recursive: true);
  });

  // ---------------------------------------------------------- fixtures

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

  File writeTwoToneColumnsPng(
    String name,
    int width,
    int height,
    int splitCol,
  ) {
    final image = img.Image(width: width, height: height);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        if (x < splitCol) {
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
  File writeStripesPng(String name, int width, int height) {
    final image = img.Image(width: width, height: height);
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

  File portraitPhoto([String name = 'portrait.png']) =>
      writeSolidPng(name, 40, 80, 128, 128, 128);

  File landscapePhoto([String name = 'landscape.png']) =>
      writeSolidPng(name, 80, 40, 128, 128, 128);

  // 40x80 resizes to 512x1024 and 80x40 to 1024x512 - an exact factor of
  // 12.8, so every scaled coordinate below is exact.
  final bundle = _FakeAssetBundle(const {
    MobileSamEngine.encoderAsset,
    MobileSamEngine.decoderAsset,
  });

  MobileSamEngine buildEngine(_FakeGraphFactory factory) => MobileSamEngine(
    graphFactory: factory.call,
    bundle: bundle,
    cacheDir: tempDir,
  );

  group('segmentAt', () {
    test('1: no points returns null and creates no graph', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = portraitPhoto();

      final result = await engine.segmentAt(photo.path, []);

      expect(result, isNull);
      expect(factory.requestedKeys, isEmpty);
      await engine.dispose();
    });

    test(
      '2a: feeds (80x40 landscape, foreground + background point)',
      () async {
        final factory = _FakeGraphFactory();
        final engine = buildEngine(factory);
        final photo = landscapePhoto();
        final encoder = _FakeGraph(output: fakeEmbedding());
        final decoder = _FakeGraph(output: zeroLogits());
        factory.enqueue(MobileSamEngine.encoderAsset, encoder);
        factory.enqueue(MobileSamEngine.decoderAsset, decoder);

        await engine.segmentAt(photo.path, [
          const PromptPoint(Offset(70, 10)),
          const PromptPoint(Offset(20, 30), foreground: false),
        ]);

        expect(factory.requestedKeys, [
          MobileSamEngine.encoderAsset,
          MobileSamEngine.decoderAsset,
        ]);
        expect(encoder.runFeeds, hasLength(1));
        expect(encoder.runOutputs.single, ['image_embeddings']);
        final encoderFeed = encoder.runFeeds.single['input_image']!;
        expect(encoderFeed.shape, [512, 1024, 3]);
        expect(encoderFeed.data.length, 1572864);

        expect(decoder.runFeeds, hasLength(1));
        final feeds = decoder.runFeeds.single;
        expect(feeds['point_coords']!.shape, [1, 3, 2]);
        expectCloseList(feeds['point_coords']!.data, [
          896,
          128,
          256,
          384,
          0,
          0,
        ], 1e-3);
        expect(feeds['point_labels']!.shape, [1, 3]);
        expect(feeds['point_labels']!.data, [1.0, 0.0, -1.0]);
        expect(feeds['image_embeddings']!.shape, [1, 256, 64, 64]);
        expect(feeds['mask_input']!.shape, [1, 1, 256, 256]);
        expect(feeds['mask_input']!.data.length, 65536);
        expect(feeds['mask_input']!.data, everyElement(0.0));
        expect(feeds['has_mask_input']!.data, [0.0]);
        expect(feeds['has_mask_input']!.shape, [1]);
        expect(feeds['orig_im_size']!.data, [256.0, 256.0]);
        expect(feeds['orig_im_size']!.shape, [2]);
        expect(decoder.runOutputs.single, ['low_res_masks']);

        await engine.dispose();
      },
    );

    test('2a: feeds (40x80 portrait, single point)', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = portraitPhoto();
      final encoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(output: zeroLogits());
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      await engine.segmentAt(photo.path, [const PromptPoint(Offset(10, 70))]);

      final encoderFeed = encoder.runFeeds.single['input_image']!;
      expect(encoderFeed.shape, [1024, 512, 3]);
      final feeds = decoder.runFeeds.single;
      expectCloseList(feeds['point_coords']!.data, [128, 896, 0, 0], 1e-3);
      expect(feeds['point_labels']!.data, [1.0, -1.0]);

      await engine.dispose();
    });

    test('2b: HWC data (red/blue columns, 8-bit)', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      // Columns 0-19 red, columns 20-39 blue. Resizes to 512x1024; only
      // resized columns 250-261 mix the two colours, so column 0 and column
      // 511 of the resized row stay pure.
      final photo = writeTwoToneColumnsPng('two_tone.png', 40, 80, 20);
      final encoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(output: zeroLogits());
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      await engine.segmentAt(photo.path, [const PromptPoint(Offset(1, 1))]);

      final hwc = encoder.runFeeds.single['input_image']!.data;
      expectCloseList(hwc.sublist(0, 3), [255, 0, 0], 0.5); // row0 pixel0
      expectCloseList(hwc.sublist(1533, 1536), [
        0,
        0,
        255,
      ], 0.5); // row0 pixel511
      expectCloseList(hwc.sublist(1536, 1539), [255, 0, 0], 0.5); // row1 pixel0

      await engine.dispose();
    });

    test('2c: 16-bit sources are converted to 8 bits', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = write16BitSolidPng(
        'sixteen.png',
        40,
        80,
        16448,
        32896,
        49344,
      );
      final encoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(output: zeroLogits());
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      await engine.segmentAt(photo.path, [const PromptPoint(Offset(1, 1))]);

      final hwc = encoder.runFeeds.single['input_image']!.data;
      expectCloseList(hwc.sublist(0, 3), [64, 128, 192], 0.5);
      expectCloseList(hwc.sublist(hwc.length - 3), [64, 128, 192], 0.5);

      await engine.dispose();
    });

    Future<GraphFeed> encoderFeedFor(File file) async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final encoder = _FakeGraph(output: fakeEmbedding());
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(
        MobileSamEngine.decoderAsset,
        _FakeGraph(output: zeroLogits()),
      );
      await engine.segmentAt(file.path, [const PromptPoint(Offset(1, 1))]);
      await engine.dispose();
      return encoder.runFeeds.single['input_image']!;
    }

    /// One channel of a 1024x32 HWC input, without the three columns at each
    /// side, where the resize filter is cut off.
    List<double> innerValues(GraphFeed feed, int channel) {
      expect(feed.shape, [32, 1024, 3]);
      return [
        for (var y = 0; y < 32; y++)
          for (var x = 3; x < 1021; x++)
            feed.data[(y * 1024 + x) * 3 + channel],
      ];
    }

    test('2d: a one-channel grey source fills all three channels', () async {
      final feed = await encoderFeedFor(writeGreyPng('grey.png', 40, 80, 128));

      expect(feed.data.length, 1024 * 512 * 3);
      expect(feed.data, everyElement(128.0));
    });

    test('2e: one-pixel stripes shrunk by 2 arrive as even grey', () async {
      final feed = await encoderFeedFor(
        writeStripesPng('stripes2048.png', 2048, 64),
      );

      for (var channel = 0; channel < 3; channel++) {
        expect(
          innerValues(feed, channel),
          everyElement(anyOf(127.0, 128.0)),
          reason: 'channel $channel',
        );
      }
    });

    test('2f: one-pixel stripes shrunk by 1.25 are blended', () async {
      final feed = await encoderFeedFor(
        writeStripesPng('stripes1280.png', 1280, 40),
      );

      // What the antialiased bilinear filter leaves of the stripes. Skipping
      // pixels keeps pure black and white.
      for (var channel = 0; channel < 3; channel++) {
        final values = innerValues(feed, channel);
        expect(values.reduce(min), closeTo(78, 1), reason: 'channel $channel');
        expect(values.reduce(max), closeTo(177, 1), reason: 'channel $channel');
      }
    });

    test('2g: a WebP is turned as its EXIF orientation says', () async {
      final feed = await encoderFeedFor(turnedPhoto());

      // The frame has the shown 40x80 shape.
      expect(feed.shape, [1024, 512, 3]);
      final data = feed.data;
      for (var x = 0; x < 512; x++) {
        final top = x * 3;
        final bottom = (1023 * 512 + x) * 3;
        expect(data.sublist(top, top + 3), [255, 0, 0], reason: 'top x=$x');
        expect(data.sublist(bottom, bottom + 3), [
          0,
          0,
          255,
        ], reason: 'bottom x=$x');
      }
    });

    test('3a: mask mapping (40x80 portrait, valid region 128x256)', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = portraitPhoto();
      final encoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(
        output: columnRuleLogits(
          validCols: 128,
          validRows: 256,
          leftHalfCols: 64,
        ),
      );
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      final mask = await engine.segmentAt(photo.path, [
        const PromptPoint(Offset(1, 1)),
      ]);

      expect(mask, isNotNull);
      expect(mask!.width, 40);
      expect(mask.height, 80);
      for (var y = 0; y < 80; y++) {
        for (var x = 0; x <= 17; x++) {
          expect(mask.at(x, y), 255, reason: 'x=$x y=$y should be foreground');
        }
        for (var x = 22; x < 40; x++) {
          expect(mask.at(x, y), 0, reason: 'x=$x y=$y should be background');
        }
      }

      await engine.dispose();
    });

    test('3b: mask mapping (80x40 landscape, valid region 256x128)', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = landscapePhoto();
      final encoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(
        output: columnRuleLogits(
          validCols: 256,
          validRows: 128,
          leftHalfCols: 128,
        ),
      );
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      final mask = await engine.segmentAt(photo.path, [
        const PromptPoint(Offset(1, 1)),
      ]);

      expect(mask, isNotNull);
      expect(mask!.width, 80);
      expect(mask.height, 40);
      for (var y = 0; y < 40; y++) {
        for (var x = 0; x <= 37; x++) {
          expect(mask.at(x, y), 255, reason: 'x=$x y=$y should be foreground');
        }
        for (var x = 42; x < 80; x++) {
          expect(mask.at(x, y), 0, reason: 'x=$x y=$y should be background');
        }
      }

      await engine.dispose();
    });

    test('3c: taps and mask are on the shown photo of a turned WebP', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = turnedPhoto();
      final encoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(
        output: columnRuleLogits(
          validCols: 128,
          validRows: 256,
          leftHalfCols: 64,
        ),
      );
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      final mask = await engine.segmentAt(photo.path, [
        const PromptPoint(Offset(20, 70)),
      ]);

      expectCloseList(decoder.runFeeds.single['point_coords']!.data, [
        256,
        896,
        0,
        0,
      ], 1e-3);
      expect(mask, isNotNull);
      expect(mask!.width, 40);
      expect(mask.height, 80);
      for (var y = 0; y < 80; y++) {
        for (var x = 0; x <= 17; x++) {
          expect(mask.at(x, y), 255, reason: 'x=$x y=$y should be foreground');
        }
        for (var x = 22; x < 40; x++) {
          expect(mask.at(x, y), 0, reason: 'x=$x y=$y should be background');
        }
      }

      await engine.dispose();
    });

    test(
      '4: precompute and segmentAt started together create the encoder once',
      () async {
        final factory = _FakeGraphFactory();
        final engine = buildEngine(factory);
        final photo = portraitPhoto();
        final encoder = _FakeGraph(output: fakeEmbedding());
        final decoder = _FakeGraph(output: zeroLogits());
        factory.enqueue(MobileSamEngine.encoderAsset, encoder);
        factory.enqueue(MobileSamEngine.decoderAsset, decoder);

        final precompute = engine.precompute(photo.path);
        final segment = engine.segmentAt(photo.path, [
          const PromptPoint(Offset(1, 1)),
        ]);
        await precompute;
        final mask = await segment;

        expect(mask, isNotNull);
        expect(
          factory.requestedKeys
              .where((k) => k == MobileSamEngine.encoderAsset)
              .length,
          1,
        );

        await engine.dispose();
      },
    );

    test(
      '5a: the encoder is disposed after its pass, also when it throws',
      () async {
        final factory = _FakeGraphFactory();
        final engine = buildEngine(factory);
        final photoOk = portraitPhoto('ok.png');
        final encoderOk = _FakeGraph(output: fakeEmbedding());
        final decoder = _FakeGraph(output: zeroLogits());
        factory.enqueue(MobileSamEngine.encoderAsset, encoderOk);
        factory.enqueue(MobileSamEngine.decoderAsset, decoder);

        await engine.segmentAt(photoOk.path, [const PromptPoint(Offset(1, 1))]);

        expect(encoderOk.disposeCalls, 1);
        expect(decoder.disposeCalls, 0);

        final photoBad = landscapePhoto('bad.png');
        final encoderThrows = _FakeGraph(error: StateError('boom'));
        factory.enqueue(MobileSamEngine.encoderAsset, encoderThrows);

        await expectLater(
          engine.segmentAt(photoBad.path, [const PromptPoint(Offset(1, 1))]),
          throwsA(isA<StateError>()),
        );
        expect(encoderThrows.disposeCalls, 1);

        await engine.dispose();
      },
    );

    test('5b: a failed encoder pass is retried on the same photo', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = portraitPhoto();
      final throwingEncoder = _FakeGraph(error: StateError('boom'));
      final okEncoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(output: zeroLogits());
      factory.enqueue(MobileSamEngine.encoderAsset, throwingEncoder);
      factory.enqueue(MobileSamEngine.encoderAsset, okEncoder);
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      await expectLater(
        engine.segmentAt(photo.path, [const PromptPoint(Offset(1, 1))]),
        throwsA(isA<StateError>()),
      );

      final mask = await engine.segmentAt(photo.path, [
        const PromptPoint(Offset(1, 1)),
      ]);

      expect(mask, isNotNull);
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.encoderAsset)
            .length,
        2,
      );

      await engine.dispose();
    });
  });

  group('decoder', () {
    test('6a: a failed decoder create is evicted and retried', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = portraitPhoto();
      final encoder = _FakeGraph(output: fakeEmbedding());
      final decoder = _FakeGraph(output: zeroLogits());
      factory.enqueue(MobileSamEngine.encoderAsset, encoder);
      factory.enqueue(
        MobileSamEngine.decoderAsset,
        _CreateFailure(StateError('boom')),
      );
      factory.enqueue(MobileSamEngine.decoderAsset, decoder);

      await expectLater(
        engine.segmentAt(photo.path, [const PromptPoint(Offset(1, 1))]),
        throwsA(isA<StateError>()),
      );

      final mask = await engine.segmentAt(photo.path, [
        const PromptPoint(Offset(1, 1)),
      ]);

      expect(mask, isNotNull);
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.encoderAsset)
            .length,
        1,
      );
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.decoderAsset)
            .length,
        2,
      );

      await engine.dispose();
    });

    test(
      '6b: the decoder is created once across two taps, disposed by dispose()',
      () async {
        final factory = _FakeGraphFactory();
        final engine = buildEngine(factory);
        final photo = portraitPhoto();
        final encoder = _FakeGraph(output: fakeEmbedding());
        final decoder = _FakeGraph(output: zeroLogits());
        factory.enqueue(MobileSamEngine.encoderAsset, encoder);
        factory.enqueue(MobileSamEngine.decoderAsset, decoder);

        await engine.segmentAt(photo.path, [const PromptPoint(Offset(1, 1))]);
        await engine.segmentAt(photo.path, [const PromptPoint(Offset(2, 2))]);

        expect(
          factory.requestedKeys
              .where((k) => k == MobileSamEngine.decoderAsset)
              .length,
          1,
        );
        expect(decoder.disposeCalls, 0);

        await engine.dispose();

        expect(decoder.disposeCalls, 1);
      },
    );

    test(
      '6c: two concurrent taps after precompute create the decoder once',
      () async {
        final factory = _FakeGraphFactory();
        final engine = buildEngine(factory);
        final photo = portraitPhoto();
        final encoder = _FakeGraph(output: fakeEmbedding());
        final decoder = _FakeGraph(output: zeroLogits());
        factory.enqueue(MobileSamEngine.encoderAsset, encoder);
        factory.enqueue(MobileSamEngine.decoderAsset, decoder);

        await engine.precompute(photo.path);
        final a = engine.segmentAt(photo.path, [
          const PromptPoint(Offset(1, 1)),
        ]);
        final b = engine.segmentAt(photo.path, [
          const PromptPoint(Offset(2, 2)),
        ]);
        final results = await Future.wait([a, b]);

        expect(results[0], isNotNull);
        expect(results[1], isNotNull);
        expect(
          factory.requestedKeys
              .where((k) => k == MobileSamEngine.decoderAsset)
              .length,
          1,
        );

        await engine.dispose();
      },
    );
  });

  group('disk cache', () {
    test(
      '7a: a second engine on the same cacheDir reads the disk cache',
      () async {
        final factoryA = _FakeGraphFactory();
        final engineA = buildEngine(factoryA);
        final photo = portraitPhoto();
        final encoderA = _FakeGraph(output: fakeEmbedding());
        final decoderA = _FakeGraph(output: zeroLogits());
        factoryA.enqueue(MobileSamEngine.encoderAsset, encoderA);
        factoryA.enqueue(MobileSamEngine.decoderAsset, decoderA);

        final maskA = await engineA.segmentAt(photo.path, [
          const PromptPoint(Offset(10, 70)),
        ]);
        expect(maskA, isNotNull);

        final cacheDir = Directory('${tempDir.path}/sam_embeddings');
        final entries = cacheDir.listSync().whereType<File>().toList();
        expect(entries, hasLength(1));
        expect(entries.single.path, endsWith('.bin'));
        expect(entries.single.lengthSync(), 4194320);
        expect(
          cacheDir.listSync().where((e) => e.path.endsWith('.tmp')),
          isEmpty,
        );

        final factoryB = _FakeGraphFactory();
        final engineB = buildEngine(factoryB);
        final decoderB = _FakeGraph(output: zeroLogits());
        factoryB.enqueue(MobileSamEngine.decoderAsset, decoderB);

        final maskB = await engineB.segmentAt(photo.path, [
          const PromptPoint(Offset(10, 70)),
        ]);

        expect(factoryB.requestedKeys, [MobileSamEngine.decoderAsset]);
        expect(
          decoderB.runFeeds.single['image_embeddings']!.data,
          encoderA.output,
        );
        expectCloseList(decoderB.runFeeds.single['point_coords']!.data, [
          128,
          896,
          0,
          0,
        ], 1e-3);
        expect(maskB, maskA);

        await engineA.dispose();
        await engineB.dispose();
      },
    );

    test('7b: a wrong-length disk entry is deleted and recomputed', () async {
      final factoryA = _FakeGraphFactory();
      final engineA = buildEngine(factoryA);
      final photo = portraitPhoto();
      factoryA.enqueue(
        MobileSamEngine.encoderAsset,
        _FakeGraph(output: fakeEmbedding()),
      );
      factoryA.enqueue(
        MobileSamEngine.decoderAsset,
        _FakeGraph(output: zeroLogits()),
      );
      await engineA.segmentAt(photo.path, [const PromptPoint(Offset(10, 70))]);

      final cacheDir = Directory('${tempDir.path}/sam_embeddings');
      final binFile = cacheDir.listSync().whereType<File>().single;
      final bytes = binFile.readAsBytesSync();
      // 16 (header) + 4 * 1000: a multiple of 4 past the header, so the
      // Int32List/Float32List views would read it without throwing if the
      // exact-length check did not exist.
      binFile.writeAsBytesSync(bytes.sublist(0, 4016));

      final factoryC = _FakeGraphFactory();
      final engineC = buildEngine(factoryC);
      factoryC.enqueue(
        MobileSamEngine.encoderAsset,
        _FakeGraph(output: fakeEmbedding()),
      );
      factoryC.enqueue(
        MobileSamEngine.decoderAsset,
        _FakeGraph(output: zeroLogits()),
      );

      final mask = await engineC.segmentAt(photo.path, [
        const PromptPoint(Offset(10, 70)),
      ]);

      expect(mask, isNotNull);
      expect(factoryC.requestedKeys, contains(MobileSamEngine.encoderAsset));
      final rewritten = cacheDir.listSync().whereType<File>().single;
      expect(rewritten.lengthSync(), 4194320);

      await engineA.dispose();
      await engineC.dispose();
    });

    test('7c: disk cache prune keeps the last-saved entry', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final cacheDir = Directory('${tempDir.path}/sam_embeddings');

      final binPaths = <String>[];
      for (var k = 1; k <= 8; k++) {
        final photo = portraitPhoto('p$k.png');
        factory.enqueue(
          MobileSamEngine.encoderAsset,
          _FakeGraph(output: fakeEmbedding()),
        );
        final before = binPathsOf(cacheDir);
        await engine.precompute(photo.path);
        final after = binPathsOf(cacheDir);
        final added = after.difference(before);
        expect(added, hasLength(1), reason: 'p$k should add one entry');
        binPaths.add(added.single);
      }

      expect(cacheDir.listSync().whereType<File>(), hasLength(8));

      final now = DateTime.now();
      for (var k = 1; k <= 8; k++) {
        File(
          binPaths[k - 1],
        ).setLastModifiedSync(now.add(Duration(hours: 1, minutes: k)));
      }

      final p9 = portraitPhoto('p9.png');
      factory.enqueue(
        MobileSamEngine.encoderAsset,
        _FakeGraph(output: fakeEmbedding()),
      );
      final beforeP9 = binPathsOf(cacheDir);
      await engine.precompute(p9.path);
      final afterP9 = binPathsOf(cacheDir);
      final p9Bin = afterP9.difference(beforeP9).single;

      expect(afterP9, hasLength(8));
      expect(
        afterP9.contains(binPaths[0]),
        isFalse,
        reason: 'p1 should be pruned',
      );
      for (var k = 2; k <= 8; k++) {
        expect(
          afterP9.contains(binPaths[k - 1]),
          isTrue,
          reason: 'p$k should stay',
        );
      }
      expect(afterP9.contains(p9Bin), isTrue);

      await engine.dispose();
    });

    test('7d: the in-memory cache holds two embeddings', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photoA = portraitPhoto('a.png');
      final photoB = portraitPhoto('b.png');
      final photoC = portraitPhoto('c.png');
      for (var i = 0; i < 3; i++) {
        factory.enqueue(
          MobileSamEngine.encoderAsset,
          _FakeGraph(output: fakeEmbedding()),
        );
      }

      await engine.precompute(photoA.path);
      await engine.precompute(photoB.path);
      await engine.precompute(photoC.path);
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.encoderAsset)
            .length,
        3,
      );

      final cacheDir = Directory('${tempDir.path}/sam_embeddings');
      for (final entry in cacheDir.listSync().whereType<File>()) {
        entry.deleteSync();
      }
      factory.enqueue(
        MobileSamEngine.decoderAsset,
        _FakeGraph(output: zeroLogits()),
      );

      await engine.segmentAt(photoC.path, [const PromptPoint(Offset(1, 1))]);
      await engine.segmentAt(photoB.path, [const PromptPoint(Offset(1, 1))]);
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.encoderAsset)
            .length,
        3,
        reason: 'C and B are still in memory',
      );

      factory.enqueue(
        MobileSamEngine.encoderAsset,
        _FakeGraph(output: fakeEmbedding()),
      );
      await engine.segmentAt(photoA.path, [const PromptPoint(Offset(1, 1))]);
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.encoderAsset)
            .length,
        4,
        reason: 'A was evicted from memory when C was stored',
      );

      await engine.dispose();
    });

    test('7e: a changed mtime busts the cache key', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = portraitPhoto();
      factory.enqueue(
        MobileSamEngine.encoderAsset,
        _FakeGraph(output: fakeEmbedding()),
      );
      factory.enqueue(
        MobileSamEngine.decoderAsset,
        _FakeGraph(output: zeroLogits()),
      );

      await engine.segmentAt(photo.path, [const PromptPoint(Offset(1, 1))]);
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.encoderAsset)
            .length,
        1,
      );

      photo.setLastModifiedSync(DateTime.now().add(const Duration(hours: 2)));
      factory.enqueue(
        MobileSamEngine.encoderAsset,
        _FakeGraph(output: fakeEmbedding()),
      );

      await engine.segmentAt(photo.path, [const PromptPoint(Offset(1, 1))]);
      expect(
        factory.requestedKeys
            .where((k) => k == MobileSamEngine.encoderAsset)
            .length,
        2,
      );

      await engine.dispose();
    });

    test('7f: an entry under the key without v2 is not read', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final photo = turnedPhoto();
      final stat = photo.statSync();
      final oldKey =
          '${stat.size}_${stat.modified.millisecondsSinceEpoch}_'
          '${photo.path.hashCode.toRadixString(16)}';
      // A full-length entry with the sizes of the stored 80x40 pixels.
      final entry = Uint8List(16 + fakeEmbedding().lengthInBytes);
      Int32List.view(entry.buffer, 0, 4).setAll(0, [80, 40, 1024, 512]);
      Directory('${tempDir.path}/sam_embeddings').createSync();
      File(
        '${tempDir.path}/sam_embeddings/$oldKey.bin',
      ).writeAsBytesSync(entry);
      factory.enqueue(
        MobileSamEngine.encoderAsset,
        _FakeGraph(output: fakeEmbedding()),
      );
      factory.enqueue(
        MobileSamEngine.decoderAsset,
        _FakeGraph(output: zeroLogits()),
      );

      final mask = await engine.segmentAt(photo.path, [
        const PromptPoint(Offset(20, 70)),
      ]);

      expect(factory.requestedKeys, contains(MobileSamEngine.encoderAsset));
      expect((mask!.width, mask.height), (40, 80));

      await engine.dispose();
    });
  });

  group('undecodable photo', () {
    test('8: segmentAt throws before the encoder is created', () async {
      final factory = _FakeGraphFactory();
      final engine = buildEngine(factory);
      final badFile = File('${tempDir.path}/bad.png')
        ..writeAsBytesSync(Uint8List.fromList([1, 2, 3, 4]));
      // Precondition: decodeImage really returns null for these bytes.
      expect(img.decodeImage(badFile.readAsBytesSync()), isNull);

      await engine.precompute(badFile.path);

      await expectLater(
        engine.segmentAt(badFile.path, [const PromptPoint(Offset(1, 1))]),
        throwsA(isA<StateError>()),
      );
      expect(factory.requestedKeys, isEmpty);

      await engine.dispose();
    });

    test(
      '8: precompute on a missing path completes without throwing',
      () async {
        final factory = _FakeGraphFactory();
        final engine = buildEngine(factory);

        await engine.precompute('${tempDir.path}/does_not_exist.png');

        expect(factory.requestedKeys, isEmpty);
        await engine.dispose();
      },
    );
  });

  group('isAvailable', () {
    test(
      '9: true only when both the encoder and decoder assets load',
      () async {
        final factory = _FakeGraphFactory();
        final both = MobileSamEngine(
          graphFactory: factory.call,
          bundle: _FakeAssetBundle(const {
            MobileSamEngine.encoderAsset,
            MobileSamEngine.decoderAsset,
          }),
          cacheDir: tempDir,
        );
        expect(await both.isAvailable(), isTrue);
        await both.dispose();

        final encoderOnly = MobileSamEngine(
          graphFactory: factory.call,
          bundle: _FakeAssetBundle(const {MobileSamEngine.encoderAsset}),
          cacheDir: tempDir,
        );
        expect(await encoderOnly.isAvailable(), isFalse);
        await encoderOnly.dispose();

        final decoderOnly = MobileSamEngine(
          graphFactory: factory.call,
          bundle: _FakeAssetBundle(const {MobileSamEngine.decoderAsset}),
          cacheDir: tempDir,
        );
        expect(await decoderOnly.isAvailable(), isFalse);
        await decoderOnly.dispose();
      },
    );
  });
}

/// Fixed 256*64*64 encoder output. The value changes from index to index so
/// a disk round trip can be compared element-wise, not just by length.
Float32List fakeEmbedding() {
  const length = 256 * 64 * 64;
  final out = Float32List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (i % 1000) / 8;
  }
  return out;
}

/// The `.bin` file paths currently under [cacheDir], or an empty set when
/// the directory does not exist yet (before the first save).
Set<String> binPathsOf(Directory cacheDir) {
  if (!cacheDir.existsSync()) return {};
  return cacheDir.listSync().whereType<File>().map((f) => f.path).toSet();
}

/// A 256x256 decoder output that is 0.0 everywhere - used where the mask
/// shape matters but its content does not.
Float32List zeroLogits() =>
    Float32List(MobileSamEngine.lowResSide * MobileSamEngine.lowResSide);

/// A 256x256 decoder output for case 3: 1.0 in the left half of the valid
/// ([validCols] x [validRows]) region, 0.0 in its right half, and 1.0 in the
/// padded area outside the valid region - so a mapping that reads the
/// padding shows 255 where 0 is expected, and the right half is exactly 0.0
/// (not negative) to pin the `> 0` comparison.
Float32List columnRuleLogits({
  required int validCols,
  required int validRows,
  required int leftHalfCols,
}) {
  const side = MobileSamEngine.lowResSide;
  final out = Float32List(side * side);
  for (var row = 0; row < side; row++) {
    for (var col = 0; col < side; col++) {
      final insideValid = row < validRows && col < validCols;
      final double value;
      if (!insideValid) {
        value = 1.0;
      } else if (col < leftHalfCols) {
        value = 1.0;
      } else {
        value = 0.0;
      }
      out[row * side + col] = value;
    }
  }
  return out;
}

/// Asserts that [actual] has the same length as [expected] and that every
/// element is within [tolerance] of its counterpart.
void expectCloseList(
  List<double> actual,
  List<double> expected,
  double tolerance,
) {
  expect(actual.length, expected.length);
  for (var i = 0; i < expected.length; i++) {
    expect(actual[i], closeTo(expected[i], tolerance), reason: 'index $i');
  }
}

/// Fake [OrtGraph]: records every `run` call's feeds and requested output
/// names, counts `dispose` calls, and either answers every requested output
/// with [output] or throws [error].
class _FakeGraph implements OrtGraph {
  _FakeGraph({this.output, this.error});

  final Float32List? output;
  final Object? error;

  final List<Map<String, GraphFeed>> runFeeds = [];
  final List<List<String>> runOutputs = [];
  int disposeCalls = 0;

  @override
  Future<Map<String, Float32List>> run(
    Map<String, GraphFeed> feeds,
    List<String> outputs,
  ) async {
    runFeeds.add(feeds);
    runOutputs.add(outputs);
    final runError = error;
    if (runError != null) throw runError;
    return {for (final name in outputs) name: output!};
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}

/// Queued in [_FakeGraphFactory] in place of a graph to make that create
/// fail with [error].
class _CreateFailure {
  const _CreateFailure(this.error);

  final Object error;
}

/// Fake `graphFactory` seam: records every asset key requested, in order,
/// and hands back one queued graph (or fails the create with a queued
/// [_CreateFailure]) per call, per asset key. Always awaits a real
/// microtask before returning or throwing: a create that throws
/// synchronously would never reach MobileSamEngine's eviction code (it
/// stores the future only after the factory call returns), and the
/// concurrent-tap cases need the create to still be pending when the second
/// tap arrives.
class _FakeGraphFactory {
  final List<String> requestedKeys = [];
  final Map<String, List<Object>> _queued = {};

  void enqueue(String assetKey, Object graphOrFailure) {
    _queued.putIfAbsent(assetKey, () => []).add(graphOrFailure);
  }

  Future<OrtGraph> call(String assetKey) async {
    await Future<void>.delayed(Duration.zero);
    requestedKeys.add(assetKey);
    final queue = _queued[assetKey];
    if (queue == null || queue.isEmpty) {
      throw StateError('no fake graph queued for $assetKey');
    }
    final next = queue.removeAt(0);
    if (next is _CreateFailure) throw next.error;
    return next as OrtGraph;
  }
}

/// Fake [AssetBundle] for `isAvailable()`: answers [availableKeys] and
/// throws for anything else, as a real bundle does for a missing asset.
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
