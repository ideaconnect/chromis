import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:chromis/core/models/layer.dart';
import 'package:chromis/features/editor/widgets/bubble_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A tail tip the user dragged INSIDE the body used to draw a wedge (speech,
/// whisper, shout) or a dot chain (thought) at the body's edge beyond the
/// tip - on the tip's own side, not the far one - because `_ellipseEdge`
/// (`lib/features/editor/widgets/bubble_view.dart`) has no notion of "inside"
/// and always projects the center→tip ray out to the ellipse (#74, found
/// while rendering #72's `Offset(0.1, -1.0)`). The fix: a tip strictly inside
/// the body ellipse draws no tail at all, in every shape.
///
/// These helpers are a copy of `bubble_painter_scale_test.dart`'s picture
/// set-up, not a shared import - #73 (the drop shadow) may change that file,
/// and the two should be free to drift independently.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const width = 420;
  const height = 336;
  const fill = Color(0xFFFF0000);
  const outline = Color(0xFF0000FF);

  const boxSize = Size(420, 336);

  Future<Uint8List> paint(BubbleLayer layer) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    BubblePainter(layer).paint(canvas, boxSize);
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

  int differingPixels(Uint8List a, Uint8List b) {
    var differing = 0;
    for (var i = 0; i < a.length; i += 4) {
      if (classOf(a, i) != classOf(b, i)) differing++;
    }
    return differing;
  }

  BubbleLayer layerWithTail(BubbleShape shape, Offset tail) => BubbleLayer(
    id: 'b',
    name: 'b',
    shape: shape,
    fillColor: fill,
    strokeColor: outline,
    tail: tail,
  );

  // Model r² 0.01, 0.40 and 0.44 at box 2 - all well inside the body ellipse.
  const insideTips = [Offset(0.1, -1.0), Offset(-0.5, -0.6), Offset(0.3, -0.4)];

  const tailShapes = [
    BubbleShape.speech,
    BubbleShape.whisper,
    BubbleShape.shout,
  ];

  group('speech, whisper and shout: an inside tip draws no tail', () {
    for (final shape in tailShapes) {
      for (final tip in insideTips) {
        test('${shape.name}, tip $tip', () async {
          final inside = await paint(layerWithTail(shape, tip));
          // Offset(0, 0) sits on the body's bottom edge, where none of the
          // three already draws a tail on `main` - the baseline for "no tail".
          final noTail = await paint(layerWithTail(shape, Offset.zero));
          final differing = differingPixels(inside, noTail);
          expect(
            differing,
            lessThanOrEqualTo(20),
            reason:
                '$differing pixels differ between tip $tip and no tail at '
                'all for ${shape.name}',
          );
        });
      }
    }
  });

  group('thought: an inside tip draws no dots', () {
    for (final tip in insideTips) {
      test('tip $tip paints no outline inside the shrunk body', () async {
        final rgba = await paint(layerWithTail(BubbleShape.thought, tip));
        final body = bubbleBodyRect(boxSize);
        final center = body.center;
        final rx = body.width / 2 * 0.8;
        final ry = body.height / 2 * 0.8;
        var outlineInside = 0;
        for (var y = 0; y < height; y++) {
          final dy = (y + 0.5) - center.dy;
          for (var x = 0; x < width; x++) {
            final i = (y * width + x) * 4;
            if (classOf(rgba, i) != 2) continue;
            final dx = (x + 0.5) - center.dx;
            if ((dx * dx) / (rx * rx) + (dy * dy) / (ry * ry) < 1) {
              outlineInside++;
            }
          }
        }
        expect(
          outlineInside,
          0,
          reason:
              '$outlineInside outline pixels sit inside the shrunk body for '
              'tip $tip',
        );
      });
    }

    test('the three inside tips paint the same picture', () async {
      final first = await paint(
        layerWithTail(BubbleShape.thought, insideTips[0]),
      );
      for (final tip in insideTips.skip(1)) {
        final rgba = await paint(layerWithTail(BubbleShape.thought, tip));
        final differing = differingPixels(first, rgba);
        expect(
          differing,
          lessThanOrEqualTo(20),
          reason: '$differing pixels differ between ${insideTips[0]} and $tip',
        );
      }
    });
  });

  group('a tip outside the body still draws its tail', () {
    const shapes = [
      BubbleShape.speech,
      BubbleShape.whisper,
      BubbleShape.shout,
      BubbleShape.thought,
    ];
    const outsideTails = {
      // BubbleLayer's default.
      'the default tail': Offset(-0.28, 0.86),
      // The knob in #70's screenshot.
      'the reported tail': Offset(0.671, 0.842),
    };

    for (final shape in shapes) {
      for (final outside in outsideTails.entries) {
        test('${shape.name}, ${outside.key}', () async {
          // This catches a fix that drops every tail rather than only an
          // inside one: both boxes would be equally empty, which test 1/2
          // alone cannot see.
          final inside = await paint(layerWithTail(shape, insideTips.first));
          final rgba = await paint(layerWithTail(shape, outside.value));
          final differing = differingPixels(inside, rgba);
          expect(
            differing,
            greaterThan(500),
            reason:
                '$differing pixels differ between an inside tip and '
                '${outside.key} for ${shape.name}',
          );
        });
      }
    }
  });
}
