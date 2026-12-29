import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:chromis/features/segmentation/engines/inpaint/fill_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// `rgbaBytes` against bytes worked out from the formulas below, for every
/// channel count a decoded photo can have, and `decodeFillSource` against
/// dart:ui, which the editor shows a photo with, for every EXIF orientation.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const width = 7;
  const height = 5;

  // A formula of its own per channel, so a swapped or shifted byte shows.
  int red(int x, int y) => x * 30 + y;
  int green(int x, int y) => y * 50 + x;
  int blue(int x, int y) => 255 - x * 20 - y * 3;
  int alpha(int x, int y) => 40 + x * 7 + y * 11;
  int grey(int x, int y) => x * 30 + y * 5 + 1;

  img.Image picture(int numChannels, List<int> Function(int x, int y) rgba) {
    final image = img.Image(
      width: width,
      height: height,
      numChannels: numChannels,
    );
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final [r, g, b, a] = rgba(x, y);
        image.setPixelRgba(x, y, r, g, b, a);
      }
    }
    return image;
  }

  List<int> bytes(List<int> Function(int x, int y) rgba) => [
    for (var y = 0; y < height; y++)
      for (var x = 0; x < width; x++) ...rgba(x, y),
  ];

  List<int> colour(int x, int y) => [red(x, y), green(x, y), blue(x, y), 255];

  test('three channels get an alpha of 255', () {
    expect(rgbaBytes(picture(3, colour)), bytes(colour));
  });

  test('one channel is repeated as grey', () {
    List<int> expected(int x, int y) => [
      grey(x, y),
      grey(x, y),
      grey(x, y),
      255,
    ];

    expect(rgbaBytes(picture(1, expected)), bytes(expected));
  });

  test('two channels are grey and alpha', () {
    List<int> expected(int x, int y) => [
      grey(x, y),
      grey(x, y),
      grey(x, y),
      alpha(x, y),
    ];

    expect(rgbaBytes(picture(2, expected)), bytes(expected));
  });

  test('four channels keep their alpha', () {
    List<int> expected(int x, int y) => [
      red(x, y),
      green(x, y),
      blue(x, y),
      alpha(x, y),
    ];

    expect(rgbaBytes(picture(4, expected)), bytes(expected));
  });

  test('a decoded JPEG gives the bytes getBytes gives', () {
    final decoded = decodeFillSource(img.encodeJpg(picture(3, colour)))!;
    expect(decoded.numChannels, 3);

    expect(rgbaBytes(decoded), decoded.getBytes(order: img.ChannelOrder.rgba));
  });

  for (var orientation = 1; orientation <= 8; orientation++) {
    test('a WebP with EXIF orientation $orientation decodes as Flutter shows '
        'it', () async {
      final image = picture(3, colour)..exif.imageIfd.orientation = orientation;
      final Uint8List file = img.encodeWebP(image);
      // Precondition: the orientation is still pending after decoding.
      expect(img.decodeImage(file)!.exif.imageIfd.orientation, orientation);
      final codec = await ui.instantiateImageCodec(file);
      final shown = (await codec.getNextFrame()).image;
      final shownBytes = await shown.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );

      final decoded = decodeFillSource(file)!;

      expect(shown.width, orientation >= 5 ? height : width);
      expect((decoded.width, decoded.height), (shown.width, shown.height));
      expect(rgbaBytes(decoded), shownBytes!.buffer.asUint8List());
      expect(decoded.exif.imageIfd.orientation ?? 1, 1);
      shown.dispose();
      codec.dispose();
    });
  }
}
