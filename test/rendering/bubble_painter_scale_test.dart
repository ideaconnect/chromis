import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:chromis/core/models/layer.dart';
import 'package:chromis/features/editor/widgets/bubble_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// [BubblePainter] paints the box it is given, and that box is a different
/// size on every surface: the canvas on screen in the editor, Home's tiles and
/// the frame strip, the export screen's preview, every export size. The
/// layer's own scale is applied only after the painter has drawn. So a bubble
/// has one shape everywhere only if every length in the painter is a fraction
/// of its box; a length in painter pixels draws one shape in a 600 px preview
/// and another in a 4000 px export.
///
/// That is what #70 was: a tail shorter than 4 painter pixels was dropped, and
/// the editor paints a photo-sized canvas's bubble in a box about 12 px wide,
/// so the tail the user was aiming was missing on screen and present in the
/// export. The whisper's dashes had the same flaw one level down: path
/// measuring follows a curve only to within a fixed distance in the path's own
/// units, so dashes measured in a small box landed elsewhere.
///
/// Each case paints the same layer twice into the same 420 x 336 picture: once
/// in a 2x box, and once in a 0.05x box under a 40x canvas scale. The fill and
/// the outline are opaque colours nothing else uses, so each pixel sorts into
/// fill, outline or neither. The grey drop shadow stays out of the comparison:
/// its elevation does not follow the canvas scale, so it differs between the
/// two boxes whatever the painter does. Anything beyond edge anti-aliasing is
/// a length that does not follow the box.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const width = 420;
  const height = 336;
  const fill = Color(0xFFFF0000);
  const outline = Color(0xFF0000FF);

  /// More pixels than this may not change class between the two boxes. Edge
  /// anti-aliasing changes at most 1 here (Flutter 3.44); the mildest wrong
  /// shape this was checked against (the tail's base pulled in by a fixed
  /// 14 px while the length guards follow the box) changes at least 1754 in
  /// every case it turns red.
  const maxDiffering = 20;

  Future<Uint8List> paint(BubbleLayer layer, double box, double zoom) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(zoom);
    BubblePainter(layer).paint(canvas, kBubbleBaseSize * box);
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
    picture.dispose();
    try {
      final data = await image.toByteData();
      return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  }

  /// 1 = fill, 2 = outline, 0 = neither (background, shadow, a blended edge).
  int classOf(Uint8List rgba, int i) {
    final r = rgba[i], g = rgba[i + 1], b = rgba[i + 2], a = rgba[i + 3];
    if (a < 192 || g > 64) return 0;
    if (r > 192 && b < 64) return 1;
    if (b > 192 && r < 64) return 2;
    return 0;
  }

  const tails = {
    // The knob in #70's screenshot.
    'the reported tail': Offset(0.671, 0.842),
    // BubbleLayer's default.
    'the default tail': Offset(-0.28, 0.86),
    // A tip next to the body's centre, where the tail's anchor on the body
    // edge has a fallback of its own.
    'a tip next to the centre': Offset(0.1, -1.0),
  };
  const shapes = [
    BubbleShape.speech,
    BubbleShape.whisper,
    BubbleShape.shout,
    BubbleShape.thought,
  ];

  for (final shape in shapes) {
    for (final tail in tails.entries) {
      test(
        '${shape.name}, ${tail.key}: a 0.05x box draws the 2x shape',
        () async {
          final layer = BubbleLayer(
            id: 'b',
            name: 'b',
            shape: shape,
            fillColor: fill,
            strokeColor: outline,
            tail: tail.value,
          );
          final big = await paint(layer, 2, 1);
          final small = await paint(layer, 0.05, 40);

          final counts = [0, 0, 0];
          var differing = 0;
          for (var i = 0; i < big.length; i += 4) {
            final a = classOf(big, i);
            counts[a]++;
            if (a != classOf(small, i)) differing++;
          }
          expect(
            counts[1],
            greaterThan(0),
            reason: 'the 2x box paints no fill',
          );
          expect(
            counts[2],
            greaterThan(0),
            reason: 'the 2x box paints no outline',
          );
          expect(
            differing,
            lessThanOrEqualTo(maxDiffering),
            reason:
                '$differing pixels are fill, outline or neither in one box and '
                'not in the other (2x: ${counts[1]} fill, ${counts[2]} outline)',
          );
        },
      );
    }
  }

  // Every length is a multiple of the box, so an empty box (a canvas laid out
  // at zero width) must not turn them into NaN: the dot chain and the dashes
  // assert on a NaN offset or a non-finite matrix in debug.
  for (final shape in BubbleShape.values) {
    test('${shape.name}: an empty box paints without throwing', () {
      final recorder = ui.PictureRecorder();
      BubblePainter(
        BubbleLayer(id: 'b', name: 'b', shape: shape),
      ).paint(Canvas(recorder), Size.zero);
      recorder.endRecording().dispose();
    });
  }
}
