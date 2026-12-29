import 'dart:typed_data';

import 'package:chromis/features/segmentation/alpha_mask.dart';
import 'package:chromis/features/segmentation/engines/inpaint/inpaint_engine.dart';
import 'package:chromis/features/segmentation/engines/object/ort_graph.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import '../support/turned_webp.dart';

/// Host tests for [InpaintEngine] (MI-GAN) with a faked [OrtGraph], as
/// mobile_sam_engine_test.dart does for MobileSamEngine. No host test pinned
/// the full pre/post composite before this file (#96): the fake always
/// answers an all-white fill, so a test can check every pixel around it.

/// Fixtures for issue #96: 16-bit, 1-bit and palette-with-tRNS sources that
/// must decode through `decodeFillSource` to plain 8-bit RGBA before the
/// engine builds the model input or reads the composite base. Duplicated
/// from content_fill_test.dart, against MI-GAN's own window.
const fillSourceWidth = 160;
const fillSourceHeight = 120;
const fillRegionX0 = 75,
    fillRegionY0 = 55,
    fillRegionX1 = 84,
    fillRegionY1 = 64;

// MI-GAN's window around the region, from `inpaintWindow` (margin 5 on a
// 10x10 box, side 20): x 70-89, y 50-69.
const fillWindowX0 = 70,
    fillWindowY0 = 50,
    fillWindowX1 = 89,
    fillWindowY1 = 69;

bool inFillRegion(int x, int y) =>
    x >= fillRegionX0 &&
    x <= fillRegionX1 &&
    y >= fillRegionY0 &&
    y <= fillRegionY1;

bool inFillWindow(int x, int y) =>
    x >= fillWindowX0 &&
    x <= fillWindowX1 &&
    y >= fillWindowY0 &&
    y <= fillWindowY1;

AlphaMask fillSourceRegionMask() {
  final alpha = Uint8List(fillSourceWidth * fillSourceHeight);
  for (var y = fillRegionY0; y <= fillRegionY1; y++) {
    for (var x = fillRegionX0; x <= fillRegionX1; x++) {
      alpha[y * fillSourceWidth + x] = 255;
    }
  }
  return AlphaMask(
    width: fillSourceWidth,
    height: fillSourceHeight,
    alpha: alpha,
  );
}

/// One 8-bit picture, (x, y) -> (r, g, b, a). Not flat outside the region, so
/// a wrong byte or position changes a value; every value below converts
/// exactly (uint16 -> uint8 is `>> 8`, uint1 -> uint8 is 0/255), so every
/// comparison against it is exact, never "within 1".
({int r, int g, int b, int a}) fillPicturePixel(int x, int y) => (
  r: (x * 7 + y * 3) % 256,
  g: (x * 5 + y * 11) % 256,
  b: (x * 13 + y * 2) % 256,
  a: 40 + ((x * 3 + y * 7) % 216),
);

/// 1-bit tone: exactly representable in 1 bit (0 or 255), still varying.
int fillToneAt(int x, int y) => (x ~/ 3 + y ~/ 5).isEven ? 255 : 0;

/// A 256-entry palette with alphas 0, 128 and 255 among the colours.
({int r, int g, int b, int a}) fillPaletteColor(int index) => (
  r: index,
  g: (index * 2) % 256,
  b: (index * 5) % 256,
  a: index % 3 == 0 ? 0 : (index % 3 == 1 ? 128 : 255),
);

int fillPaletteIndexAt(int x, int y) => (x + y * 7) % 256;

/// The source picture's RGBA at (x, y) for the named fixture - what every
/// fill must read outside its window, and never change the alpha of.
({int r, int g, int b, int a}) fillSourcePixel(String name, int x, int y) {
  switch (name) {
    case '1-bit gray':
      final tone = fillToneAt(x, y);
      return (r: tone, g: tone, b: tone, a: 255);
    case 'palette with tRNS':
      return fillPaletteColor(fillPaletteIndexAt(x, y));
    case '16-bit RGBA':
      return fillPicturePixel(x, y);
    default: // '16-bit RGB' and 'turned WebP'
      final p = fillPicturePixel(x, y);
      return (r: p.r, g: p.g, b: p.b, a: 255);
  }
}

void _expectFillFormat(Uint8List bytes, img.Format format) {
  final decoded = img.decodePng(bytes);
  expect(decoded, isNotNull);
  expect(decoded!.format, format);
}

void _expectFillPaletteSource(Uint8List bytes) {
  final decoded = img.decodePng(bytes);
  expect(decoded, isNotNull);
  expect(decoded!.hasPalette, isTrue);
  expect(decoded.numChannels, 4);
}

void _expectFillTwin(Uint8List bytes) {
  final decoded = img.decodePng(bytes);
  expect(decoded, isNotNull);
  expect(decoded!.format, img.Format.uint8);
  expect(decoded.numChannels, 4);
  expect(decoded.hasPalette, isFalse);
}

Uint8List fillSource16BitRgb() {
  final image = img.Image(
    width: fillSourceWidth,
    height: fillSourceHeight,
    format: img.Format.uint16,
  );
  for (var y = 0; y < fillSourceHeight; y++) {
    for (var x = 0; x < fillSourceWidth; x++) {
      final p = fillPicturePixel(x, y);
      image.setPixelRgb(x, y, p.r * 257, p.g * 257, p.b * 257);
    }
  }
  final bytes = Uint8List.fromList(img.encodePng(image));
  _expectFillFormat(bytes, img.Format.uint16);
  return bytes;
}

Uint8List fillSource16BitRgba() {
  final image = img.Image(
    width: fillSourceWidth,
    height: fillSourceHeight,
    format: img.Format.uint16,
    numChannels: 4,
  );
  for (var y = 0; y < fillSourceHeight; y++) {
    for (var x = 0; x < fillSourceWidth; x++) {
      final p = fillPicturePixel(x, y);
      image.setPixelRgba(x, y, p.r * 257, p.g * 257, p.b * 257, p.a * 257);
    }
  }
  final bytes = Uint8List.fromList(img.encodePng(image));
  _expectFillFormat(bytes, img.Format.uint16);
  return bytes;
}

Uint8List fillSource1BitGray() {
  final image = img.Image(
    width: fillSourceWidth,
    height: fillSourceHeight,
    format: img.Format.uint1,
    numChannels: 1,
  );
  for (var y = 0; y < fillSourceHeight; y++) {
    for (var x = 0; x < fillSourceWidth; x++) {
      image.setPixelR(x, y, fillToneAt(x, y) == 255 ? 1 : 0);
    }
  }
  final bytes = Uint8List.fromList(img.encodePng(image));
  _expectFillFormat(bytes, img.Format.uint1);
  return bytes;
}

Uint8List fillSourcePaletteWithTrns() {
  final image = img.Image(
    width: fillSourceWidth,
    height: fillSourceHeight,
    numChannels: 4,
    withPalette: true,
  );
  for (var i = 0; i < 256; i++) {
    final c = fillPaletteColor(i);
    image.palette!.setRgba(i, c.r, c.g, c.b, c.a);
  }
  for (var y = 0; y < fillSourceHeight; y++) {
    for (var x = 0; x < fillSourceWidth; x++) {
      image.setPixelIndex(x, y, fillPaletteIndexAt(x, y));
    }
  }
  final bytes = Uint8List.fromList(img.encodePng(image));
  _expectFillPaletteSource(bytes);
  return bytes;
}

/// The picture as a WebP that is shown turned by its EXIF orientation (#125).
Uint8List fillSourceTurnedWebP() =>
    turnedWebP(fillSourceWidth, fillSourceHeight, (x, y) {
      final p = fillPicturePixel(x, y);
      return (r: p.r, g: p.g, b: p.b);
    });

Uint8List fillSourceTwin(String name) {
  final image = img.Image(
    width: fillSourceWidth,
    height: fillSourceHeight,
    numChannels: 4,
  );
  for (var y = 0; y < fillSourceHeight; y++) {
    for (var x = 0; x < fillSourceWidth; x++) {
      final p = fillSourcePixel(name, x, y);
      image.setPixelRgba(x, y, p.r, p.g, p.b, p.a);
    }
  }
  final bytes = Uint8List.fromList(img.encodePng(image));
  _expectFillTwin(bytes);
  return bytes;
}

final fillSourceFixtures = <String, Uint8List Function()>{
  '16-bit RGB': fillSource16BitRgb,
  '16-bit RGBA': fillSource16BitRgba,
  '1-bit gray': fillSource1BitGray,
  'palette with tRNS': fillSourcePaletteWithTrns,
  'turned WebP': fillSourceTurnedWebP,
};

final fillSourceTwinFixtures = <String, Uint8List Function()>{
  for (final name in fillSourceFixtures.keys) name: () => fillSourceTwin(name),
};

/// Fake [OrtGraph]: records every run's feeds and always answers an all-1.0
/// `output` tensor (3x512x512), like `_FakeGraph` in mobile_sam_engine_test
/// but fixed to MI-GAN's shape - the fake can't see `_preprocess`, so the
/// tests that must catch a garbled model INPUT compare the recorded feed.
class FakeInpaintGraph implements OrtGraph {
  final List<Map<String, GraphFeed>> runFeeds = [];

  @override
  Future<Map<String, Float32List>> run(
    Map<String, GraphFeed> feeds,
    List<String> outputs,
  ) async {
    runFeeds.add(feeds);
    final output = Float32List(3 * 512 * 512)..fillRange(0, 3 * 512 * 512, 1.0);
    return {for (final name in outputs) name: output};
  }

  @override
  Future<void> dispose() async {}
}

Future<({Uint8List? out, GraphFeed feed})> runInpaint(
  Uint8List bytes,
  AlphaMask mask,
) async {
  final graph = FakeInpaintGraph();
  final engine = InpaintEngine(() async => graph);
  final out = await engine.inpaint(bytes, mask);
  return (out: out, feed: graph.runFeeds.single['input']!);
}

void main() {
  group('InpaintEngine', () {
    for (final name in fillSourceFixtures.keys) {
      test(
        '$name: filled, outside the window matches the picture, alpha kept',
        () async {
          final run = await runInpaint(
            fillSourceFixtures[name]!(),
            fillSourceRegionMask(),
          );
          expect(run.out, isNotNull, reason: name);
          final filled = img.decodePng(run.out!)!;
          expect(filled.width, fillSourceWidth, reason: name);
          expect(filled.height, fillSourceHeight, reason: name);
          for (var y = 0; y < fillSourceHeight; y++) {
            for (var x = 0; x < fillSourceWidth; x++) {
              final expected = fillSourcePixel(name, x, y);
              final p = filled.getPixel(x, y);
              if (!inFillWindow(x, y)) {
                expect(p.r.toInt(), expected.r, reason: '$name r $x,$y');
                expect(p.g.toInt(), expected.g, reason: '$name g $x,$y');
                expect(p.b.toInt(), expected.b, reason: '$name b $x,$y');
                expect(p.a.toInt(), expected.a, reason: '$name a $x,$y');
              } else if (inFillRegion(x, y)) {
                // The fake's white, after the cubic upscale from the 512
                // field - see inpaint_engine.dart L399, "keep the original
                // alpha".
                expect(
                  p.r.toInt(),
                  greaterThanOrEqualTo(254),
                  reason: '$name r $x,$y',
                );
                expect(
                  p.g.toInt(),
                  greaterThanOrEqualTo(254),
                  reason: '$name g $x,$y',
                );
                expect(
                  p.b.toInt(),
                  greaterThanOrEqualTo(254),
                  reason: '$name b $x,$y',
                );
                expect(p.a.toInt(), expected.a, reason: '$name a $x,$y');
              }
            }
          }
        },
      );

      test("$name: feed and result equal its 8-bit twin's", () async {
        final mask = fillSourceRegionMask();
        final run = await runInpaint(fillSourceFixtures[name]!(), mask);
        final twinRun = await runInpaint(fillSourceTwinFixtures[name]!(), mask);
        expect(run.out, isNotNull, reason: name);
        expect(twinRun.out, isNotNull, reason: name);
        expect(run.feed.shape, twinRun.feed.shape, reason: name);
        for (var i = 0; i < run.feed.data.length; i++) {
          expect(
            run.feed.data[i],
            twinRun.feed.data[i],
            reason: '$name feed[$i]',
          );
        }
        final a = img.decodePng(run.out!)!;
        final b = img.decodePng(twinRun.out!)!;
        for (var y = 0; y < fillSourceHeight; y++) {
          for (var x = 0; x < fillSourceWidth; x++) {
            final pa = a.getPixel(x, y);
            final pb = b.getPixel(x, y);
            expect(pa.r, pb.r, reason: '$name r $x,$y');
            expect(pa.g, pb.g, reason: '$name g $x,$y');
            expect(pa.b, pb.b, reason: '$name b $x,$y');
            expect(pa.a, pb.a, reason: '$name a $x,$y');
          }
        }
      });
    }
  });
}
