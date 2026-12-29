import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// A WebP that its EXIF says to show turned a quarter clockwise
/// (orientation 6). It is shown [width] x [height] with the colour [shown]
/// gives at (x, y), so its pixels are stored [height] x [width].
Uint8List turnedWebP(
  int width,
  int height,
  ({int r, int g, int b}) Function(int x, int y) shown,
) {
  final image = img.Image(width: height, height: width);
  for (final p in image) {
    final colour = shown(width - 1 - p.y, p.x);
    p
      ..r = colour.r
      ..g = colour.g
      ..b = colour.b;
  }
  image.exif.imageIfd.orientation = 6;
  final bytes = img.encodeWebP(image);
  // Precondition: the orientation is still pending after decoding.
  final decoded = img.decodeImage(bytes)!;
  expect(decoded.width, height);
  expect(decoded.exif.imageIfd.orientation, 6);
  return bytes;
}

/// The photo of the mask engine tests: shown 40x80, red on top, blue below.
Uint8List turnedRedOverBlueWebP() => turnedWebP(
  40,
  80,
  (x, y) => y < 40 ? (r: 255, g: 0, b: 0) : (r: 0, g: 0, b: 255),
);
