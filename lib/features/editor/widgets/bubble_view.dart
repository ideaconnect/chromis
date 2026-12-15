import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/models/layer.dart';

/// Base logical size of a bubble's bounding box (before the layer's own scale).
/// The body occupies the upper portion; the tail draws into the lower band by
/// default, but may point any direction (#78).
const Size kBubbleBaseSize = Size(210, 168);

/// Tail tip in box-pixel space from the normalized [BubbleLayer.tail].
/// dx is in body-half-widths from the body center; dy is in lower-band units
/// from the body's bottom (negative values reach up past the body). The tip is
/// clamped to the box, not the body, so tails can point sideways or up. A tip
/// that lands strictly inside the body draws no tail at all (#74).
Offset bubbleTailTip(BubbleLayer layer, Size size) {
  final body = bubbleBodyRect(size);
  final cx = body.center.dx + layer.tail.dx * (body.width / 2);
  final ty = body.bottom + layer.tail.dy * (size.height - body.bottom);
  return Offset(cx.clamp(0.0, size.width), ty.clamp(0.0, size.height));
}

/// The bubble body rect within a box of [size] (upper ~68%, inset).
Rect bubbleBodyRect(Size size) => Rect.fromLTWH(
  size.width * 0.06,
  size.height * 0.05,
  size.width * 0.88,
  size.height * 0.63,
);

/// Inverse of [bubbleTailTip]: converts a box-pixel point back to the
/// normalized tail value (clamped to what the box can display).
Offset bubbleTailFromLocal(Offset local, Size size) {
  final body = bubbleBodyRect(size);
  final dx = (local.dx - body.center.dx) / (body.width / 2);
  final dy = (local.dy - body.bottom) / (size.height - body.bottom);
  // The box clamps the tip anyway - mirror those limits in normalized space.
  final dxMax = (size.width - body.center.dx) / (body.width / 2);
  final dyMin = (0 - body.bottom) / (size.height - body.bottom);
  return Offset(dx.clamp(-dxMax, dxMax), dy.clamp(dyMin, 1.0));
}

/// The largest font size ≤ [maxSize] at which [text] (width-wrapped) fits
/// inside [bounds]. Shared by the live [BubbleView] and the export renderer so
/// what the user sees is what the export ships - long captions used to clip
/// in preview but spill outside the bubble in export (#79).
double bubbleFitFontSize({
  required String text,
  required String fontFamily,
  required double maxSize,
  required Size bounds,
}) {
  if (text.trim().isEmpty || bounds.isEmpty) return maxSize;
  bool fits(double size) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontFamily: fontFamily,
          fontSize: size,
          height: 1.05,
          fontWeight: FontWeight.w700,
        ),
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: bounds.width);
    final ok = tp.height <= bounds.height && tp.width <= bounds.width;
    tp.dispose();
    return ok;
  }

  if (fits(maxSize)) return maxSize;
  var lo = 6.0;
  var hi = maxSize;
  for (var i = 0; i < 7; i++) {
    final mid = (lo + hi) / 2;
    if (fits(mid)) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  // `lo` is the largest *tried* size that fits, but the 6.0 floor is returned
  // unverified: a pathologically long caption can overflow even at 6 pt. The
  // floor is in the units of [bounds]; the caption's callers measure at the
  // base box through [bubbleCaptionFit], so it is 6 base units, the same share
  // of the bubble on every surface (#77). The render paths ([BubbleView] and
  // ProjectRenderer._paintBubble) cap the line count via
  // [bubbleCaptionMaxLines] + ellipsis and clip to the body so that floor can
  // never paint over the outline/tail.
  return lo;
}

/// How many of the laid-out [lines], from the first, fit within [height] by
/// their measured heights; at least one. Used to cap and ellipsize a caption
/// that overflows even the [bubbleFitFontSize] floor, so it can never spill
/// past the bubble body.
///
/// The heights are the paragraph's own, not `1.05 x fontSize`: the paragraph
/// rounds each line's height to a whole unit, and the fit decides on that
/// rounded height, so a cap computed from the unrounded one cut captions the
/// fit had verified - the golden's caption fits at 16.6 on 5 lines of 17 and
/// was capped at 4 (#79). For a caption that fits, every line fits.
int bubbleCaptionMaxLines(List<LineMetrics> lines, double height) {
  var bottom = 0.0;
  var count = 0;
  for (final line in lines) {
    bottom += line.height;
    if (bottom > height) break;
    count++;
  }
  return count < 1 ? 1 : count;
}

/// The caption's box in base units: the body of a [kBubbleBaseSize] box, inset
/// by 10 units. Every surface lays the caption out in this box and scales the
/// drawing to its own (#79).
final Rect kBubbleCaptionRect = bubbleBodyRect(kBubbleBaseSize).deflate(10);

/// The caption's auto-fit in base units: the font size to lay the caption out
/// at in [kBubbleCaptionRect], and its line cap.
///
/// Every surface lays the caption out at these numbers in the base box and
/// scales the drawing, never the font: [BubbleView] in the editor and its
/// thumbnails, the export renderer at every output size and the Bubble
/// panel's hint. Measured in each surface's own pixels, the 6.0 floor was a
/// different share of the bubble on each (#77). Laid out at a scaled font,
/// the paragraph rounds each line's height to a whole pixel of that surface
/// (Skia's `InternalLineMetrics::height()`), so at a font of a pixel or two
/// the lines came out up to a tenth looser or tighter than the export's, and
/// the paragraph could outgrow the box the fit had measured (#79).
({double fontSize, int maxLines}) bubbleCaptionFit(BubbleLayer layer) {
  final bounds = kBubbleCaptionRect.size;
  final fontSize = bubbleFitFontSize(
    text: layer.text,
    fontFamily: layer.fontFamily,
    maxSize: layer.fontSize,
    bounds: bounds,
  );
  final tp = TextPainter(
    text: TextSpan(
      text: layer.text,
      style: TextStyle(
        fontFamily: layer.fontFamily,
        fontSize: fontSize,
        height: 1.05,
        fontWeight: FontWeight.w700,
      ),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
  )..layout(maxWidth: bounds.width);
  final lines = tp.computeLineMetrics();
  tp.dispose();
  return (
    fontSize: fontSize,
    maxLines: bubbleCaptionMaxLines(lines, bounds.height),
  );
}

/// Renders a [BubbleLayer] as crisp vector paths (a shape body + tail) with a
/// centered, reflowing caption. Sized in logical units × [scale]; the layer's
/// own transform (scale/rotation) is applied by the enclosing widgets.
class BubbleView extends StatelessWidget {
  const BubbleView({super.key, required this.layer, required this.scale});

  final BubbleLayer layer;
  final double scale;

  @override
  Widget build(BuildContext context) {
    // The fit below is measured here in build, not by the Text it sizes, so a
    // font that finishes loading after the first frame - an imported font at
    // startup, a device font on a reopened project - would re-lay the caption
    // out in the right face at the WRONG size. The engine announces every font
    // load; measuring again on it is what keeps the caption inside the body.
    return ListenableBuilder(
      listenable: PaintingBinding.instance.systemFonts,
      builder: (context, _) => _bubble(),
    );
  }

  Widget _bubble() {
    final size = kBubbleBaseSize * scale;
    // The caption sits inside the body (upper ~68% of the box), padded.
    final bodyRect = bubbleBodyRect(size);
    final captionRect = bodyRect.deflate(10 * scale);
    // The caption is laid out at the base box and the base fit, and only its
    // drawing is scaled to this box - so the paragraph is the one the fit
    // measured, with the lines the export draws (#79). Laid out at the scaled
    // font, its lines rounded to whole pixels of this box. A caption too long
    // to fit even at the floor size is capped to whole lines and ellipsized,
    // then clipped to the body - so it can never paint over the outline/tail.
    // Normal captions fit within maxLines and are unaffected.
    final (:fontSize, :maxLines) = bubbleCaptionFit(layer);
    return SizedBox(
      width: size.width,
      height: size.height,
      child: Stack(
        children: [
          Positioned.fill(child: CustomPaint(painter: BubblePainter(layer))),
          Positioned.fromRect(
            rect: captionRect,
            child: FittedBox(
              fit: BoxFit.fill,
              child: SizedBox.fromSize(
                size: kBubbleCaptionRect.size,
                child: ClipRect(
                  child: Center(
                    child: Text(
                      layer.text,
                      textAlign: TextAlign.center,
                      maxLines: maxLines,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: layer.fontFamily,
                        fontSize: fontSize,
                        height: 1.05,
                        color: layer.textColor,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Paints the bubble body + tail as vector paths. Exposed (not private) so a
/// golden test can drive it directly.
class BubblePainter extends CustomPainter {
  BubblePainter(this.layer);

  final BubbleLayer layer;

  /// The drop shadow in base-box units: how far below the outline it falls,
  /// and the blur's sigma. With the colour, these were fitted to the
  /// `drawShadow` they replaced, as an export at layer scale 1 drew it under
  /// flutter_tester (view ratio 3), so the goldens keep their look: over the
  /// five shapes the closest alpha came from a 10-10.5 drop, a 7.25-7.5 sigma
  /// and an alpha of 19-20, and at these round values the darkest shadow
  /// pixel is 19 of 255, the old one's 18-21 (#73).
  static const double shadowDrop = 10;
  static const double shadowSigma = 7.5;
  static const Color shadowColor = Color(0x14000000);

  @override
  void paint(Canvas canvas, Size size) {
    // Nothing to draw, and every length below is a multiple of the box: an
    // empty one would turn them into NaN.
    if (size.isEmpty) return;
    final body = bubbleBodyRect(size);
    // One base-box unit in this painter's pixels. The editor paints the box at
    // the canvas-on-screen scale and the export at the output scale, so every
    // length here is a multiple of the box: a length in pixels draws a
    // different shape on every surface (#70).
    final boxUnit = size.width / kBubbleBaseSize.width;
    final path = switch (layer.shape) {
      BubbleShape.speech => _speech(body, size, boxUnit),
      BubbleShape.thought => _thought(body, size),
      BubbleShape.shout => _shout(body, size, boxUnit),
      BubbleShape.caption => _captionBox(body),
      // Same silhouette as speech; the outline goes dashed below (#80).
      BubbleShape.whisper => _speech(body, size, boxUnit),
    };

    final fill = Paint()
      ..style = PaintingStyle.fill
      ..color = layer.fillColor;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.shortestSide * 0.018
      ..strokeJoin = StrokeJoin.round
      ..color = layer.strokeColor;

    // Soft drop shadow for the comic feel: the outline moved down and
    // blurred, both lengths in box units like every other here (#73). Not
    // `canvas.drawShadow`: it takes two inputs, an elevation and the device
    // pixel ratio of view 0, and nothing from the canvas matrix, while the
    // layer's scale reaches this picture only through the matrix (and a
    // phone's ratio only when the editor's picture is drawn). So that shadow
    // shrank as the layer grew, and an export's came out the ratio times the
    // editor's, on Skia and on Impeller alike. An elevation times the
    // matrix's scale does not fix it: the matrix holds no device ratio, and
    // on Skia it still missed most shapes. A mask blur and a shifted path
    // follow the matrix on both renderers.
    //
    // The drop is turned back by the layer's own rotation, which every
    // surface applies after this painter, so the shadow falls down the page
    // as `drawShadow`'s did, the same way for every bubble on it.
    final rotation = layer.transform.rotation;
    canvas.drawPath(
      path.shift(
        Offset(math.sin(rotation), math.cos(rotation)) * (shadowDrop * boxUnit),
      ),
      Paint()
        ..color = shadowColor
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, shadowSigma * boxUnit),
    );
    canvas.drawPath(path, fill);
    if (layer.shape == BubbleShape.whisper) {
      canvas.drawPath(
        _dashedOutline(
          path,
          size.shortestSide * 0.055,
          size.shortestSide * 0.035,
          boxUnit,
        ),
        stroke..strokeCap = StrokeCap.round,
      );
    } else {
      canvas.drawPath(path, stroke);
    }

    if (layer.shape == BubbleShape.thought) {
      _thoughtDots(canvas, body, size, fill, stroke);
    }
  }

  /// Rebuilds [source]'s outline as dash segments (whisper).
  ///
  /// The outline is measured at the base box's size and the dashes scaled
  /// back to [boxUnit]: path measuring follows a curve only to within a fixed
  /// distance in the path's own units, so measured in a small box (the
  /// editor's, on a big canvas) the dashes landed elsewhere than in an export
  /// (#70).
  static Path _dashedOutline(
    Path source,
    double dash,
    double gap,
    double boxUnit,
  ) {
    final base = source.transform(
      Matrix4.diagonal3Values(1 / boxUnit, 1 / boxUnit, 1).storage,
    );
    final baseDash = dash / boxUnit;
    final baseGap = gap / boxUnit;
    final dashed = Path();
    for (final metric in base.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = math.min(distance + baseDash, metric.length);
        dashed.addPath(metric.extractPath(distance, end), Offset.zero);
        distance = end + baseGap;
      }
    }
    return dashed.transform(
      Matrix4.diagonal3Values(boxUnit, boxUnit, 1).storage,
    );
  }

  /// Tail-less rounded narration box (#80).
  static Path _captionBox(Rect body) => Path()
    ..addRRect(
      RRect.fromRectAndRadius(body, Radius.circular(body.height * 0.14)),
    );

  Offset _tailTip(Size size) => bubbleTailTip(layer, size);

  /// The point where the center→[tip] ray leaves the body ellipse, used to
  /// anchor tails/dots for any direction. Returns null when [tip] lies
  /// strictly inside the body ellipse: such a tip draws no tail at all (#74).
  static Offset? _ellipseEdge(Rect body, Offset tip) {
    final d = tip - body.center;
    final rx = body.width / 2;
    final ry = body.height / 2;
    final k2 = (d.dx * d.dx) / (rx * rx) + (d.dy * d.dy) / (ry * ry);
    if (k2 < 1) return null;
    return body.center + d / math.sqrt(k2);
  }

  /// A triangular tail from just inside the body edge to [tip], unioned with
  /// the body path so any direction yields one clean outline (#78).
  static Path _tailTriangle(
    Rect body,
    Offset tip,
    double boxUnit, {
    double halfWidth = 0,
  }) {
    final edge = _ellipseEdge(body, tip);
    if (edge == null) return Path();
    final d = tip - edge;
    if (d.distance < 4 * boxUnit) return Path();
    final unit = d / d.distance;
    final perp = Offset(-unit.dy, unit.dx);
    final half = halfWidth > 0 ? halfWidth : body.width * 0.12;
    // Pull the base inward so the union fully swallows it.
    final base = edge - unit * math.min(14 * boxUnit, d.distance / 2);
    return Path()
      ..moveTo(base.dx + perp.dx * half, base.dy + perp.dy * half)
      ..lineTo(tip.dx, tip.dy)
      ..lineTo(base.dx - perp.dx * half, base.dy - perp.dy * half)
      ..close();
  }

  Path _speech(Rect body, Size size, double boxUnit) {
    final r = Radius.circular(body.height * 0.42);
    final bodyPath = Path()..addRRect(RRect.fromRectAndRadius(body, r));
    final tail = _tailTriangle(body, _tailTip(size), boxUnit);
    return tail.getBounds().isEmpty
        ? bodyPath
        : Path.combine(PathOperation.union, bodyPath, tail);
  }

  /// Cloud-scalloped thought body - quadratic bumps around the body ellipse
  /// (replaces the old plain oval, which was the weakest-looking shape) (#80).
  Path _thought(Rect body, Size size) {
    const bumps = 9;
    final rx = body.width / 2;
    final ry = body.height / 2;
    final center = body.center;
    Offset onEllipse(double a) =>
        Offset(center.dx + math.cos(a) * rx, center.dy + math.sin(a) * ry);
    final path = Path();
    const step = 2 * math.pi / bumps;
    var prev = onEllipse(0);
    path.moveTo(prev.dx, prev.dy);
    for (var i = 1; i <= bumps; i++) {
      final next = onEllipse(step * i);
      final mid = Offset.lerp(prev, next, 0.5)!;
      final ctrl = center + (mid - center) * 1.38;
      path.quadraticBezierTo(ctrl.dx, ctrl.dy, next.dx, next.dy);
      prev = next;
    }
    return path..close();
  }

  void _thoughtDots(
    Canvas canvas,
    Rect body,
    Size size,
    Paint fill,
    Paint stroke,
  ) {
    final tip = _tailTip(size);
    // The chain starts where the tail leaves the body - following the tail's
    // direction instead of always hanging from bottom-center (#78). A tip
    // inside the body draws no dots at all (#74).
    final start = _ellipseEdge(body, tip);
    if (start == null) return;
    for (var i = 0; i < 3; i++) {
      final t = (i + 1) / 4;
      final c = Offset.lerp(start, tip, t)!;
      final rad = body.height * 0.09 * (1 - t * 0.5);
      canvas.drawCircle(c, rad, fill);
      canvas.drawCircle(c, rad, stroke);
    }
  }

  Path _shout(Rect body, Size size, double boxUnit) {
    // Spiky "burst" star around the body ellipse.
    final center = body.center;
    final rx = body.width / 2;
    final ry = body.height / 2;
    const points = 14;
    final star = Path();
    for (var i = 0; i < points * 2; i++) {
      final a = math.pi * i / points - math.pi / 2;
      final spike = i.isEven ? 1.0 : 0.72;
      final p = Offset(
        center.dx + math.cos(a) * rx * spike,
        center.dy + math.sin(a) * ry * spike,
      );
      if (i == 0) {
        star.moveTo(p.dx, p.dy);
      } else {
        star.lineTo(p.dx, p.dy);
      }
    }
    star.close();

    // A jagged lightning-style tail - shout no longer ignores the tail (#78).
    // A tip inside the body draws no tail at all (#74).
    final tip = _tailTip(size);
    final edge = _ellipseEdge(body, tip);
    if (edge == null) return star;
    final d = tip - edge;
    if (d.distance < 10 * boxUnit) return star;
    final unit = d / d.distance;
    final perp = Offset(-unit.dy, unit.dx);
    final half = body.width * 0.10;
    final base = edge - unit * math.min(14 * boxUnit, d.distance / 2);
    final kinkOut = Offset.lerp(base, tip, 0.55)! + perp * (half * 0.55);
    final kinkBack = Offset.lerp(base, tip, 0.45)! - perp * (half * 0.55);
    final tail = Path()
      ..moveTo(base.dx + perp.dx * half, base.dy + perp.dy * half)
      ..lineTo(kinkOut.dx, kinkOut.dy)
      ..lineTo(tip.dx, tip.dy)
      ..lineTo(kinkBack.dx, kinkBack.dy)
      ..lineTo(base.dx - perp.dx * half, base.dy - perp.dy * half)
      ..close();
    return Path.combine(PathOperation.union, star, tail);
  }

  @override
  bool shouldRepaint(BubblePainter old) => old.layer != layer;
}
