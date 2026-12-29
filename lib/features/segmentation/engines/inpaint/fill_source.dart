import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Decodes the photo at [bytes] for the fill and mask engines, which read it
/// with [rgbaBytes] as one byte per channel. That converts only the channel
/// count, so a 16-bit, 1/2/4-bit or palette source is converted to 8-bit RGBA
/// here first.
///
/// The result is the photo as the editor shows it: `package:image` leaves a
/// WebP's EXIF orientation to the caller, so it is applied here. An 8-bit
/// source without a palette and with no orientation to apply comes back as
/// decoded, with no extra copy.
img.Image? decodeFillSource(Uint8List bytes) {
  var src = img.decodeImage(bytes);
  if (src == null) return null;
  if (src.format != img.Format.uint8 || src.hasPalette) {
    src = src.convert(
      format: img.Format.uint8,
      numChannels: 4,
      noAnimation: true,
    );
  }
  return (src.exif.imageIfd.orientation ?? 1) != 1
      ? img.bakeOrientation(src)
      : src;
}

/// The pixels of [image], as [decodeFillSource] returns it, as row-major
/// RGBA, one byte per channel.
///
/// The same bytes as `getBytes(order: img.ChannelOrder.rgba)`. A photo with
/// three channels (every JPEG) is widened here in one loop, because
/// getBytes converts it pixel by pixel (package:image 4.13.1): 711 ms
/// against 39 ms for 4096x3072 on a PC.
Uint8List rgbaBytes(img.Image image) {
  assert(image.format == img.Format.uint8 && !image.hasPalette);
  if (image.numChannels != 3) {
    return image.getBytes(order: img.ChannelOrder.rgba);
  }
  final rgb = image.toUint8List();
  final rgba = Uint8List(image.width * image.height * 4);
  for (var o = 0, p = 0; o < rgba.length; o += 4, p += 3) {
    rgba[o] = rgb[p];
    rgba[o + 1] = rgb[p + 1];
    rgba[o + 2] = rgb[p + 2];
    rgba[o + 3] = 255;
  }
  return rgba;
}
