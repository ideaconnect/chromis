import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Decodes the photo at [bytes] for the fill and mask engines, which read it
/// with `getBytes(order: img.ChannelOrder.rgba)` as one byte per channel.
/// getBytes converts only the channel count (package:image 4.13.1), so a
/// 16-bit, 1/2/4-bit or palette source is converted to 8-bit RGBA here first;
/// an 8-bit source without a palette comes back as decoded, with no extra
/// copy.
img.Image? decodeFillSource(Uint8List bytes) {
  final src = img.decodeImage(bytes);
  if (src == null || (src.format == img.Format.uint8 && !src.hasPalette)) {
    return src;
  }
  return src.convert(
    format: img.Format.uint8,
    numChannels: 4,
    noAnimation: true,
  );
}
