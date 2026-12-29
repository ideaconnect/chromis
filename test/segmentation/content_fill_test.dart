import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chromis/features/segmentation/alpha_mask.dart';
import 'package:chromis/features/segmentation/engines/inpaint/content_fill_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import '../support/turned_webp.dart';

/// The image half of content-aware fill: which crop of the photo it runs on,
/// and whether the object is actually gone from the bytes that come back.

/// Fixtures for issue #96: 16-bit, 1-bit and palette-with-tRNS sources that
/// must decode through `decodeFillSource` to plain 8-bit RGBA before either
/// fill engine reads their bytes. Duplicated in inpaint_engine_test.dart,
/// which exercises the same sources against MI-GAN's own window.
const fillSourceWidth = 160;
const fillSourceHeight = 120;
const fillRegionX0 = 75,
    fillRegionY0 = 55,
    fillRegionX1 = 84,
    fillRegionY1 = 64;

// Outside the content-fill window, from `contentFillWindow` (margin 24 on a
// 10x10 box): x 51-108, y 31-88.
const fillWindowX0 = 51,
    fillWindowY0 = 31,
    fillWindowX1 = 108,
    fillWindowY1 = 88;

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

void main() {
  group('contentFillWindow', () {
    test('a small object in a big photo is filled at native resolution', () {
      // The whole point of windowing. MI-GAN squeezes the entire photo into
      // 512² and blows the result back up, so a 100 px object in a 2000 px
      // photo is synthesized ~25 px wide; here the window is 250 px and the
      // fill happens at the object's real size.
      final w = contentFillWindow(2000, 1500, 900, 700, 100, 80);
      expect(w.workW, w.w, reason: 'no downscale was needed');
      expect(w.workH, w.h);
      expect(w.x, lessThanOrEqualTo(900), reason: 'covers the object');
      expect(w.y, lessThanOrEqualTo(700));
      expect(w.x + w.w, greaterThanOrEqualTo(1000));
      expect(w.y + w.h, greaterThanOrEqualTo(780));
      expect(w.w, greaterThan(100), reason: 'and context around it to match');
    });

    test('the window is clamped to the photo', () {
      final w = contentFillWindow(400, 300, 0, 0, 50, 50);
      expect(w.x, 0);
      expect(w.y, 0);
      expect(w.x + w.w, lessThanOrEqualTo(400));
      expect(w.y + w.h, lessThanOrEqualTo(300));
    });

    test('a window too big to afford is downscaled, keeping its aspect', () {
      final w = contentFillWindow(2000, 1500, 200, 200, 800, 600);
      expect(w.w, greaterThan(512), reason: 'the native window is too big');
      expect(math.max(w.workW, w.workH), 512);
      expect(w.workW / w.workH, closeTo(w.w / w.h, 0.02));
    });

    test('the working size never exceeds the window', () {
      for (final box in const [
        [0, 0, 4, 4],
        [10, 10, 900, 20],
        [1990, 1490, 10, 10],
      ]) {
        final w = contentFillWindow(2000, 1500, box[0], box[1], box[2], box[3]);
        expect(w.workW, lessThanOrEqualTo(w.w), reason: '$box');
        expect(w.workH, lessThanOrEqualTo(w.h), reason: '$box');
        expect(w.workW, greaterThan(0), reason: '$box');
        expect(w.workH, greaterThan(0), reason: '$box');
      }
    });
  });

  group('ContentFillEngine', () {
    const width = 240, height = 180;
    // The object: a pure-red square on a green checkerboard, so "did it work?"
    // is a question about hue rather than about exact pixels.
    const ox = 90, oy = 60, os = 60;

    Uint8List photo() {
      final image = img.Image(width: width, height: height);
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          final light = ((x ~/ 8) + (y ~/ 8)).isEven;
          final inObject = x >= ox && x < ox + os && y >= oy && y < oy + os;
          if (inObject) {
            image.setPixelRgb(x, y, 235, 30, 30);
          } else {
            image.setPixelRgb(x, y, light ? 40 : 52, light ? 120 : 142, 60);
          }
        }
      }
      return Uint8List.fromList(img.encodePng(image));
    }

    AlphaMask objectMask(int w, int h) {
      final alpha = Uint8List(w * h);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final ix = x * width ~/ w;
          final iy = y * height ~/ h;
          if (ix >= ox && ix < ox + os && iy >= oy && iy < oy + os) {
            alpha[y * w + x] = 255;
          }
        }
      }
      return AlphaMask(width: w, height: h, alpha: alpha);
    }

    /// Every pixel the object used to occupy, as (r, g, b).
    List<List<int>> objectPixels(img.Image image) => [
      for (var y = oy; y < oy + os; y++)
        for (var x = ox; x < ox + os; x++)
          [
            image.getPixel(x, y).r.toInt(),
            image.getPixel(x, y).g.toInt(),
            image.getPixel(x, y).b.toInt(),
          ],
    ];

    for (final scale in const [1, 2]) {
      test('the object is replaced by its surroundings (mask 1/$scale)', () {
        final bytes = photo();
        final mask = objectMask(width ~/ scale, height ~/ scale);

        // The mask is routinely a different resolution than the photo - it
        // comes from a segmentation engine's own grid - so the 1/2-scale case
        // is the realistic one, not the edge case.
        return const ContentFillEngine().fill(bytes, mask).then((out) {
          expect(out, isNotNull, reason: 'a small object is fillable');
          final filled = img.decodePng(out!)!;
          expect(filled.width, width);
          expect(filled.height, height);

          final reds = objectPixels(
            filled,
          ).where((p) => p[0] > p[1] && p[0] > p[2]).length;
          expect(
            reds,
            0,
            reason:
                'every pixel of the object should now read as background '
                'green, not red',
          );
          for (final p in objectPixels(filled)) {
            expect(p[1], greaterThan(80), reason: 'filled with the green');
            expect(p[1], lessThan(190));
          }

          // Untouched photo stays untouched, byte for byte - the fill window
          // is local and the composite is weighted, so nothing outside it may
          // be resampled.
          final original = img.decodePng(bytes)!;
          for (final at in const [
            [2, 2],
            [width - 3, 2],
            [2, height - 3],
            [width - 3, height - 3],
          ]) {
            final a = filled.getPixel(at[0], at[1]);
            final b = original.getPixel(at[0], at[1]);
            expect(a.r, b.r, reason: 'corner $at');
            expect(a.g, b.g, reason: 'corner $at');
            expect(a.b, b.b, reason: 'corner $at');
          }
        });
      });
    }

    test('an empty mask is not a fill', () async {
      final out = await const ContentFillEngine().fill(
        photo(),
        AlphaMask.empty(width, height),
      );
      expect(out, isNull, reason: 'nothing was marked');
    });

    test('a mask over the whole photo is refused, not smeared', () async {
      // No known texture left to rebuild from. Returning null is what makes
      // the editor fall back to erasing and say so, instead of writing a
      // uniform blur over the picture and calling it a fill.
      final out = await const ContentFillEngine().fill(
        photo(),
        AlphaMask.filled(width, height, 255),
      );
      expect(out, isNull);
    });

    // Odd-format sources (#96): getBytes() on package:image 4.13.1 converts
    // only the channel count, not the bit depth or a palette, so a 16-bit,
    // 1-bit or palette-with-tRNS source must go through `decodeFillSource`
    // first or the engine reads garbage bytes. 160x120 photo, object at
    // x 75-84, y 55-64; outside the fill window (x 51-108, y 31-88, from
    // `contentFillWindow`) must stay untouched.
    group('odd-format sources', () {
      for (final name in fillSourceFixtures.keys) {
        test(
          '$name: filled, untouched outside the window, alpha kept',
          () async {
            final out = await const ContentFillEngine().fill(
              fillSourceFixtures[name]!(),
              fillSourceRegionMask(),
            );
            expect(out, isNotNull, reason: name);
            final filled = img.decodePng(out!)!;
            expect(filled.width, fillSourceWidth, reason: name);
            expect(filled.height, fillSourceHeight, reason: name);
            for (var y = 0; y < fillSourceHeight; y++) {
              for (var x = 0; x < fillSourceWidth; x++) {
                final p = filled.getPixel(x, y);
                final expected = fillSourcePixel(name, x, y);
                expect(p.a.toInt(), expected.a, reason: '$name alpha $x,$y');
                if (inFillWindow(x, y)) continue;
                expect(p.r.toInt(), expected.r, reason: '$name r $x,$y');
                expect(p.g.toInt(), expected.g, reason: '$name g $x,$y');
                expect(p.b.toInt(), expected.b, reason: '$name b $x,$y');
              }
            }
          },
        );

        test("$name decodes to exactly its 8-bit twin's result", () async {
          final mask = fillSourceRegionMask();
          final out = await const ContentFillEngine().fill(
            fillSourceFixtures[name]!(),
            mask,
          );
          final twinOut = await const ContentFillEngine().fill(
            fillSourceTwinFixtures[name]!(),
            mask,
          );
          expect(out, isNotNull, reason: name);
          expect(twinOut, isNotNull, reason: name);
          final a = img.decodePng(out!)!;
          final b = img.decodePng(twinOut!)!;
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
  });
}
