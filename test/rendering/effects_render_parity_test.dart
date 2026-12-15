import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chromis/core/models/frame.dart';
import 'package:chromis/core/models/layer.dart';
import 'package:chromis/core/models/layer_effects.dart';
import 'package:chromis/core/models/layer_transform.dart';
import 'package:chromis/core/theme/app_theme.dart';
import 'package:chromis/features/editor/widgets/project_canvas.dart';
import 'package:chromis/features/export/project_renderer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

/// WYSIWYG parity for the layer effects that composite a layer rather than
/// filter its pixels: the drop shadow and the blend mode.
///
/// Both are implemented twice - once as raw [Canvas] calls in
/// `layer_effects_painter.dart` for the export, once as [RenderProxyBox]es in
/// `layer_effects_box.dart` for the preview - so "they nest their saveLayers
/// the same way" is exactly the kind of claim that rots silently. These tests
/// rasterize both surfaces and compare sampled pixels.
///
/// The probes are caption bubbles: solid vector fills painted by the same
/// painter on both paths, with no async image decode to race.
void main() {
  const side = 240;

  BubbleLayer probe(
    String id,
    Color color,
    Offset position, {
    LayerEffects effects = LayerEffects.none,
    double opacity = 1,
    double scale = 1,
  }) => BubbleLayer(
    id: id,
    name: id,
    shape: BubbleShape.caption,
    fillColor: color,
    strokeColor: color,
    opacity: opacity,
    effects: effects,
    transform: LayerTransform(position: position, scale: scale),
  );

  const red = Color(0xFFFF0000);
  const cyan = Color(0xFF00FFFF);

  /// The pixel at ([x], [y]) of an image [width] pixels wide.
  Color pixelAt(ByteData data, int x, int y, {int width = side}) {
    final i = (y * width + x) * 4;
    return Color.fromARGB(
      data.getUint8(i + 3),
      data.getUint8(i),
      data.getUint8(i + 1),
      data.getUint8(i + 2),
    );
  }

  Future<ByteData> rasterizeExport(
    Frame frame, {
    int canvasSide = side,
    int outputSide = side,
  }) async {
    final image = await ProjectRenderer.renderImageSized(
      frame,
      canvasWidth: canvasSide,
      canvasHeight: canvasSide,
      outputWidth: outputSide,
    );
    try {
      return (await image.toByteData())!;
    } finally {
      image.dispose();
    }
  }

  /// Rasterizes the preview. [backdrop] paints an opaque colour BEHIND the
  /// canvas: a blending layer that is not properly isolated blends into it, so
  /// passing one is what turns the blend tests from decorative into load-
  /// bearing. Left null, the canvas sits on transparency like the export does.
  ///
  /// [appTheme] puts the canvas where the editor has it: under the app's theme
  /// and a `Material`, whose default text style is the theme's `bodyMedium`.
  /// [textScale] stands in for the phone's font size setting. Left at their
  /// defaults, the canvas sees an empty default text style and no scaling -
  /// all that the export's `TextPainter`s ever see - so a caption that takes
  /// either from its surroundings cannot show up without them.
  ///
  /// [pixelRatio] renders the canvas the way a phone's screen does: under a
  /// scale that the painters' pictures only meet when they are drawn.
  Future<ByteData> rasterizeCanvas(
    WidgetTester tester,
    Frame frame, {
    Color? backdrop,
    int canvasSide = side,
    bool appTheme = false,
    double textScale = 1,
    double pixelRatio = 1,
  }) async {
    final key = GlobalKey();
    Widget canvas = ProjectCanvas(
      frame: frame,
      width: canvasSide,
      height: canvasSide,
    );
    if (backdrop != null) {
      canvas = Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: backdrop),
          canvas,
        ],
      );
    }
    if (appTheme) {
      // Transparent, so nothing is painted behind the canvas; it still
      // installs the theme's text style as the default, as the editor's
      // Scaffold does.
      canvas = Theme(
        data: buildAppTheme(Brightness.dark),
        child: Material(type: MaterialType.transparency, child: canvas),
      );
    }
    if (textScale != 1) {
      final unscaled = canvas;
      canvas = Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: unscaled,
        ),
      );
    }
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: RepaintBoundary(
            key: key,
            child: SizedBox(
              width: side.toDouble(),
              height: side.toDouble(),
              child: canvas,
            ),
          ),
        ),
      ),
    );
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: pixelRatio);
    try {
      return (await image.toByteData())!;
    } finally {
      image.dispose();
    }
  }

  /// Asserts the two surfaces agree at every sampled point.
  void expectAgree(
    ByteData export,
    ByteData preview,
    Map<String, Offset> samples,
  ) {
    for (final entry in samples.entries) {
      final a = pixelAt(export, entry.value.dx.round(), entry.value.dy.round());
      final b = pixelAt(
        preview,
        entry.value.dx.round(),
        entry.value.dy.round(),
      );
      expect(
        [b.a, b.r, b.g, b.b],
        [
          closeTo(a.a, 0.02),
          closeTo(a.r, 0.02),
          closeTo(a.g, 0.02),
          closeTo(a.b, 0.02),
        ],
        reason: 'canvas and export disagree at ${entry.key} (export $a)',
      );
    }
  }

  /// The box around every pixel [isInk] picks, and how many it picks, in an
  /// image [width] pixels wide.
  ({Rect box, int count}) inkOf(
    ByteData data,
    bool Function(Color) isInk, {
    int width = side,
  }) {
    final height = data.lengthInBytes ~/ (4 * width);
    var left = width, top = height, right = -1, bottom = -1, count = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        if (!isInk(pixelAt(data, x, y, width: width))) continue;
        count++;
        if (x < left) left = x;
        if (x > right) right = x;
        if (y < top) top = y;
        if (y > bottom) bottom = y;
      }
    }
    if (count == 0) return (box: Rect.zero, count: 0);
    return (
      box: Rect.fromLTRB(
        left.toDouble(),
        top.toDouble(),
        right + 1.0,
        bottom + 1.0,
      ),
      count: count,
    );
  }

  /// Asserts both surfaces put the same ink in the same place: the box around
  /// it to within a pixel, and about as many pixels. Text that is wider,
  /// taller or wrapped differently moves an edge of the box by far more.
  void expectSameInk(
    ByteData export,
    ByteData preview,
    bool Function(Color) isInk,
  ) {
    final a = inkOf(export, isInk);
    final b = inkOf(preview, isInk);
    expect(a.count, greaterThan(0), reason: 'the probe draws no ink at all');
    expect(
      [b.box.left, b.box.top, b.box.right, b.box.bottom],
      [
        closeTo(a.box.left, 1),
        closeTo(a.box.top, 1),
        closeTo(a.box.right, 1),
        closeTo(a.box.bottom, 1),
      ],
      reason: 'the canvas inks ${b.box}, the export ${a.box}',
    );
    expect(
      b.count,
      closeTo(a.count, a.count * 0.03),
      reason: 'the canvas inks ${b.count} pixels, the export ${a.count}',
    );
  }

  testWidgets('a drop shadow lands in the same place in both paths', (
    tester,
  ) async {
    await tester.runAsync(() async {
      // Straight down, far enough that the shadow clears the layer entirely,
      // and hard-edged so the sample is unambiguous.
      final frame = Frame(
        id: 'f0',
        layers: [
          probe(
            'l0',
            red,
            const Offset(120, 90),
            effects: const LayerEffects(
              shadow: LayerShadow(
                enabled: true,
                distance: 60,
                blur: 0,
                opacity: 1,
              ),
            ),
          ),
        ],
      );
      final export = await rasterizeExport(frame);
      final preview = await rasterizeCanvas(tester, frame);

      expectAgree(export, preview, const {
        'layer centre': Offset(120, 90),
        'shadow centre': Offset(120, 150),
        'above the layer': Offset(120, 20),
      });

      for (final data in [export, preview]) {
        final layer = pixelAt(data, 120, 90);
        expect(layer.r, closeTo(1, 0.02), reason: 'the layer paints on top');
        final shadow = pixelAt(data, 120, 150);
        expect(shadow.a, closeTo(1, 0.02), reason: 'the shadow is opaque');
        expect(
          shadow.r + shadow.g + shadow.b,
          closeTo(0, 0.06),
          reason: 'the shadow is the shadow colour, not a copy of the layer',
        );
      }
    });
  });

  testWidgets('shadow opacity and blur agree between the paths', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final frame = Frame(
        id: 'f0',
        layers: [
          probe(
            'l0',
            red,
            const Offset(120, 80),
            // scale 2 also pins WHERE the shadow box sits in the widget tree:
            // the offset must scale with the layer, which it only does if the
            // shadow is applied inside the layer's own transform.
            scale: 2,
            effects: const LayerEffects(
              shadow: LayerShadow(
                enabled: true,
                distance: 30,
                blur: 6,
                density: 3,
                opacity: 0.5,
              ),
            ),
          ),
        ],
      );
      final export = await rasterizeExport(frame);
      final preview = await rasterizeCanvas(tester, frame);

      // distance 30 at layer scale 2 puts the shadow 60px below the layer.
      expectAgree(export, preview, const {
        'shadow core': Offset(120, 190),
        'shadow edge': Offset(60, 190),
        'layer centre': Offset(120, 80),
      });
      for (final data in [export, preview]) {
        expect(
          pixelAt(data, 120, 190).a,
          closeTo(0.5, 0.05),
          reason: 'a half-opacity shadow is half opaque',
        );
      }
    });
  });

  // Cyan multiplied over red: (0,1,1)*(1,0,0) = black. The cyan probe is the
  // BIGGER of the two, so "cyan only" is a point where the blending layer
  // covers bare canvas - the one place an un-isolated preview gives itself
  // away, because there it would multiply into the page instead.
  Frame multiplyFrame({double topOpacity = 1}) => Frame(
    id: 'f0',
    layers: [
      probe('l0', red, const Offset(120, 120), scale: 0.55),
      probe(
        'l1',
        cyan,
        const Offset(120, 120),
        scale: 1.5,
        opacity: topOpacity,
        effects: const LayerEffects(blend: LayerBlend.multiply),
      ),
    ],
  );

  // Yellow: multiplying cyan into it yields green, nothing like cyan.
  const backdrop = Color(0xFFFFFF00);
  const blendSamples = {
    'overlap': Offset(120, 120),
    'cyan over bare canvas': Offset(120, 155),
  };

  testWidgets('a Multiply layer blends against the layer below, not the page', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final frame = multiplyFrame();
      final export = await rasterizeExport(frame);
      final preview = await rasterizeCanvas(tester, frame, backdrop: backdrop);

      expectAgree(export, preview, blendSamples);

      for (final data in [export, preview]) {
        final mixed = pixelAt(data, 120, 120);
        expect(
          [mixed.r, mixed.g, mixed.b],
          [closeTo(0, 0.03), closeTo(0, 0.03), closeTo(0, 0.03)],
          reason: 'red multiplied by cyan is black',
        );
        final bare = pixelAt(data, 120, 155);
        expect(
          [bare.r, bare.g, bare.b],
          [closeTo(0, 0.03), closeTo(1, 0.03), closeTo(1, 0.03)],
          reason: 'over bare canvas the multiply layer keeps its own colour',
        );
      }
    });
  });

  testWidgets('blend composes with layer opacity the same way in both paths', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final frame = multiplyFrame(topOpacity: 0.5);
      final export = await rasterizeExport(frame);
      // No backdrop here: a half-opacity layer over bare canvas is
      // semi-transparent, so an opaque page behind the preview would show
      // through and the two surfaces could not be compared pixel for pixel.
      // Isolation is what the full-opacity test above pins down.
      final preview = await rasterizeCanvas(tester, frame);
      expectAgree(export, preview, blendSamples);
    });
  });

  // ------------------------------------------------------------- captions
  //
  // Text is the OTHER thing written twice - `ProjectRenderer._paintText` for
  // the export, `TextCaption` for the preview - and until now no parity test
  // touched it: every probe above is a BubbleLayer with the default empty
  // caption, so not one glyph was ever rasterised on both surfaces. The two
  // agree today, but the doc comment on `text_caption.dart` records that they
  // have drifted apart before, and there is plenty left to drift: tracking,
  // the stroke join, whether the stroke paints behind the fill, and the
  // duplicated `hasStroke` predicate.
  //
  // The test font draws every glyph as a filled box, which is what makes this
  // work as a probe: a fat stroke around a solid rectangle gives an
  // unambiguous ring to sample, with none of a real typeface's hinting.
  group('text captions', () {
    TextLayer caption({
      required String id,
      required double strokeWidth,
      Offset position = const Offset(120, 120),
      double fontSize = 64,
    }) => TextLayer(
      id: id,
      name: id,
      text: 'AA',
      fontFamily: 'Roboto',
      fontSize: fontSize,
      color: const Color(0xFFFF0000),
      strokeColor: const Color(0xFF00FFFF),
      strokeWidth: strokeWidth,
      transform: LayerTransform(position: position),
    );

    testWidgets('an outlined caption rasterizes identically in both paths', (
      tester,
    ) async {
      await tester.runAsync(() async {
        // A deliberately fat outline, so the ring is many pixels wide and a
        // one-pixel disagreement in join style or stroke order still lands
        // inside a sample rather than between two of them.
        final frame = Frame(
          id: 'f',
          layers: [caption(id: 't0', strokeWidth: 14)],
        );
        final export = await rasterizeExport(frame);
        final preview = await rasterizeCanvas(tester, frame);
        expectAgree(export, preview, const {
          'glyph centre': Offset(120, 120),
          'inside the stroke ring': Offset(120, 88),
          'left of the glyph block': Offset(88, 120),
          'clear of the caption': Offset(20, 20),
        });
      });
    });

    testWidgets('a caption with no outline agrees too', (tester) async {
      await tester.runAsync(() async {
        // strokeWidth 0 takes the other branch of `hasStroke`, which is
        // written out separately on each surface.
        final frame = Frame(
          id: 'f',
          layers: [caption(id: 't1', strokeWidth: 0)],
        );
        final export = await rasterizeExport(frame);
        final preview = await rasterizeCanvas(tester, frame);
        expectAgree(export, preview, const {
          'glyph centre': Offset(120, 120),
          'just outside the glyph': Offset(120, 92),
          'clear of the caption': Offset(20, 20),
        });
      });
    });

    testWidgets('a wrapped bubble caption agrees in both paths', (
      tester,
    ) async {
      await tester.runAsync(() async {
        // The bubble's own caption path: auto-fit size, line count, ellipsis
        // and inset are all constants duplicated across the two renderers.
        const frame = Frame(
          id: 'f',
          layers: [
            BubbleLayer(
              id: 'b0',
              name: 'b0',
              shape: BubbleShape.caption,
              text: 'wrap this caption over a few lines',
              transform: LayerTransform(position: Offset(120, 120)),
            ),
          ],
        );
        final export = await rasterizeExport(frame);
        final preview = await rasterizeCanvas(tester, frame);
        expectAgree(export, preview, const {
          'bubble centre': Offset(120, 120),
          'upper caption band': Offset(120, 104),
          'lower caption band': Offset(120, 134),
          'bubble body, clear of text': Offset(70, 120),
        });
      });
    });

    // #69. The editor draws its canvas under the app's Material, whose default
    // text style is the theme's `bodyMedium` (Material 3 gives it 0.25 px of
    // letter spacing), on a phone whose font size the user may have raised. A
    // caption `Text` merges both in; the export's TextPainters see neither.
    // The tests above pump under a bare Directionality - an empty default
    // style, no scaling - so they could not see it, and stayed green while the
    // editor drew a wider caption than the export.
    //
    // The bubble is the reported case: a large canvas shown small, with the
    // bubble scaled up to be read. A 2400-unit canvas in the 240 px box lays
    // the caption out at a 1.4 px font before the layer's 9x scale, so the
    // theme's 0.25 px is ~0.18 em and every line ~18% wider.
    const bigCanvas = 2400;
    const scaledBubble = Frame(
      id: 'f',
      layers: [
        BubbleLayer(
          id: 'b1',
          name: 'b1',
          shape: BubbleShape.caption,
          text: 'over a few lines of text',
          fontSize: 14,
          textColor: Color(0xFFFF0000),
          transform: LayerTransform(position: Offset(1200, 1200), scale: 9),
        ),
      ],
    );
    // The caption's red, which the white body, the dark outline and the grey
    // drop shadow all stay clear of.
    bool captionInk(Color c) => c.r > 0.6 && c.g < 0.4 && c.b < 0.4;

    testWidgets(
      'a bubble caption under the app theme is as wide as the export',
      (tester) async {
        await tester.runAsync(() async {
          final export = await rasterizeExport(
            scaledBubble,
            canvasSide: bigCanvas,
          );
          final preview = await rasterizeCanvas(
            tester,
            scaledBubble,
            canvasSide: bigCanvas,
            appTheme: true,
          );
          expectSameInk(export, preview, captionInk);
        });
      },
    );

    testWidgets('a bubble caption ignores the device text scale', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final export = await rasterizeExport(
          scaledBubble,
          canvasSide: bigCanvas,
        );
        final preview = await rasterizeCanvas(
          tester,
          scaledBubble,
          canvasSide: bigCanvas,
          textScale: 2,
        );
        expectSameInk(export, preview, captionInk);
      });
    });

    testWidgets('a Text layer ignores the device text scale', (tester) async {
      await tester.runAsync(() async {
        final frame = Frame(
          id: 'f',
          layers: [caption(id: 't2', strokeWidth: 6, fontSize: 32)],
        );
        final export = await rasterizeExport(frame);
        final preview = await rasterizeCanvas(tester, frame, textScale: 2);
        // Fill and outline; the drop shadow is only a quarter opaque.
        expectSameInk(export, preview, (c) => c.a > 0.5);
      });
    });

    // #77. The caption's auto-fit ran in painter pixels with a 6 px floor, so
    // in the editor's 0.1 box this caption stopped shrinking at 6 px - 60 base
    // units, one ellipsized line - while a 100% export fitted it at about 10
    // base units on 7 lines. An export at the editor's own scale hits the same
    // floor as the editor, which is why no test above, all 240 px out, could
    // see it. So this one also exports at the canvas's own size, scale 1, and
    // compares that caption at a tenth of its size with the editor's.
    testWidgets('a long bubble caption fits the same at every output size', (
      tester,
    ) async {
      await tester.runAsync(() async {
        const frame = Frame(
          id: 'f',
          layers: [
            BubbleLayer(
              id: 'b5',
              name: 'b5',
              shape: BubbleShape.caption,
              text:
                  'this caption is far too long to fit in the bubble at its '
                  'chosen size so the auto fit has to shrink it',
              textColor: Color(0xFFFF0000),
              transform: LayerTransform(position: Offset(1200, 1200), scale: 9),
            ),
          ],
        );
        final preview = await rasterizeCanvas(
          tester,
          frame,
          canvasSide: bigCanvas,
        );
        final export = await rasterizeExport(frame, canvasSide: bigCanvas);
        expectSameInk(export, preview, captionInk);

        final full = await rasterizeExport(
          frame,
          canvasSide: bigCanvas,
          outputSide: bigCanvas,
        );
        final fullInk = inkOf(full, captionInk, width: bigCanvas);
        // The pixel count grows with the area, so only the box is compared.
        expect(
          fullInk.count,
          greaterThan(0),
          reason: 'the 100% export inks no caption',
        );
        const shrink = bigCanvas / side;
        final canvas = inkOf(preview, captionInk).box;
        final atTenth = Rect.fromLTRB(
          fullInk.box.left / shrink,
          fullInk.box.top / shrink,
          fullInk.box.right / shrink,
          fullInk.box.bottom / shrink,
        );
        // Each edge of the box, in the editor's pixels. Every surface lays
        // the caption out at the base box and scales the drawing, so the
        // editor draws the 100% export's 7 lines of 11 base units: the top
        // and bottom edges agree, and the sides are 0.7 px apart where the
        // export's glyph edges land between this grid's pixels (Flutter
        // 3.44). Laid out at the editor's font of about 1 px, the paragraph
        // rounded each line's height to a whole pixel (1.0 against 1.07), and
        // the top edges were 5 px apart (#79); the 6 px floor put them up to
        // 19.7 px apart (#77).
        const maxEdgeGap = 1.0;
        expect(
          [canvas.left, canvas.top, canvas.right, canvas.bottom],
          [
            closeTo(atTenth.left, maxEdgeGap),
            closeTo(atTenth.top, maxEdgeGap),
            closeTo(atTenth.right, maxEdgeGap),
            closeTo(atTenth.bottom, maxEdgeGap),
          ],
          reason:
              'the canvas inks $canvas, the 100% export $atTenth at a tenth '
              'of its size',
        );
      });
    });

    // #79. A caption too long for the 6-unit floor is capped to whole lines
    // and ellipsized. The editor's paragraph then clips itself to its own box,
    // which cuts the part of the last line's glyphs that hangs below the
    // line's rounded height; the export's TextPainter was clipped only to the
    // caption box, so a 100% export drew 5 px more below this caption than
    // the editor shown at the same size. At the editor's 240 px that is under
    // a pixel, so the editor is also rendered at ten times its pixels and
    // compared with the 100% export.
    testWidgets('a capped bubble caption is cut the same in both paths', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final frame = Frame(
          id: 'f',
          layers: [
            BubbleLayer(
              id: 'b6',
              name: 'b6',
              shape: BubbleShape.caption,
              text: List.filled(40, 'far too long').join(' '),
              textColor: const Color(0xFFFF0000),
              transform: const LayerTransform(
                position: Offset(1200, 1200),
                scale: 9,
              ),
            ),
          ],
        );
        final preview = await rasterizeCanvas(
          tester,
          frame,
          canvasSide: bigCanvas,
        );
        final export = await rasterizeExport(frame, canvasSide: bigCanvas);
        expectSameInk(export, preview, captionInk);

        final large = await rasterizeCanvas(
          tester,
          frame,
          canvasSide: bigCanvas,
          pixelRatio: bigCanvas / side,
        );
        final full = await rasterizeExport(
          frame,
          canvasSide: bigCanvas,
          outputSide: bigCanvas,
        );
        final canvas = inkOf(large, captionInk, width: bigCanvas).box;
        final fullInk = inkOf(full, captionInk, width: bigCanvas);
        expect(
          fullInk.count,
          greaterThan(0),
          reason: 'the 100% export inks no caption',
        );
        expect(
          [canvas.left, canvas.top, canvas.right, canvas.bottom],
          [
            closeTo(fullInk.box.left, 1),
            closeTo(fullInk.box.top, 1),
            closeTo(fullInk.box.right, 1),
            closeTo(fullInk.box.bottom, 1),
          ],
          reason:
              'the canvas at ten times its pixels inks $canvas, the 100% '
              'export ${fullInk.box}',
        );
      });
    });
  });

  // #70. A bubble scaled up on a photo-sized canvas. Both surfaces paint the
  // bubble's box at the canvas's scale - 240 / 4000 here, a box 12.6 px wide -
  // and apply the layer's scale only afterwards, so a tail measured in painter
  // pixels used to be dropped from BOTH, and comparing the two surfaces could
  // not notice. This asserts the tail is there; `bubble_painter_scale_test`
  // pins its shape.
  testWidgets('a bubble scaled up on a big canvas keeps its tail', (
    tester,
  ) async {
    await tester.runAsync(() async {
      const frame = Frame(
        id: 'f',
        layers: [
          BubbleLayer(
            id: 'b2',
            name: 'b2',
            fillColor: red,
            tail: Offset(0.671, 0.842),
            transform: LayerTransform(position: Offset(2000, 2000), scale: 14),
          ),
        ],
      );
      final export = await rasterizeExport(frame, canvasSide: 4000);
      final preview = await rasterizeCanvas(
        tester,
        frame,
        canvasSide: 4000,
        appTheme: true,
      );
      // 10 px below the body's outline and about 10 px inside both of the
      // tail's edges.
      for (final (surface, data) in [('export', export), ('canvas', preview)]) {
        final tail = pixelAt(data, 154, 155);
        expect(
          [tail.a, tail.r, tail.g, tail.b],
          [
            closeTo(1, 0.02),
            closeTo(1, 0.02),
            closeTo(0, 0.02),
            closeTo(0, 0.02),
          ],
          reason: 'the $surface draws no tail fill at (154, 155): $tail',
        );
      }
    });
  });

  // #73. A phone draws the editor's pictures under its device pixel ratio,
  // and an export at the output size with no ratio at all, so the bubble's
  // drop shadow has one shape in both only if every length of it follows the
  // canvas matrix. `drawShadow` took view 0's ratio and an elevation instead
  // and nothing from the matrix, so an export's shadow came out that ratio
  // times the editor's. flutter_tester's view has ratio 3: the editor renders
  // at 3 here and the export at three times the output, 720 px both, and a
  // shadow built from the ratio gets the same 3 on both sides - the review
  // reads for that one.
  testWidgets('a bubble drop shadow is the same at every pixel ratio', (
    tester,
  ) async {
    await tester.runAsync(() async {
      const frame = Frame(
        id: 'f',
        layers: [
          BubbleLayer(
            id: 'b3',
            name: 'b3',
            fillColor: red,
            strokeColor: Color(0xFF0000FF),
            transform: LayerTransform(position: Offset(120, 105)),
          ),
        ],
      );
      final export = await rasterizeExport(frame, outputSide: 3 * side);
      final preview = await rasterizeCanvas(tester, frame, pixelRatio: 3);
      final a = export.buffer.asUint8List(
        export.offsetInBytes,
        export.lengthInBytes,
      );
      final b = preview.buffer.asUint8List(
        preview.offsetInBytes,
        preview.lengthInBytes,
      );
      expect(b.length, a.length, reason: 'the two pictures differ in size');

      // Black at any alpha, or nothing: the shadow and the empty canvas
      // around it. The fill, the outline and their edges all carry colour.
      bool shadowOrEmpty(Uint8List d, int i) => d[i] + d[i + 1] + d[i + 2] == 0;
      // A pixel differs when its alpha moves by more than 2 levels of 255.
      // The two surfaces differ in none (Flutter 3.44); `main`'s
      // `drawShadow` differs in 36033, and the mildest wrong shape this was
      // checked against (the drop a fixed 4 px, the blur in box units) in
      // 4159.
      const maxDiffering = 20;
      var shadow = 0, differing = 0, worst = 0;
      for (var i = 0; i < a.length; i += 4) {
        if (!shadowOrEmpty(a, i) || !shadowOrEmpty(b, i)) continue;
        if (a[i + 3] > 0) shadow++;
        final delta = (a[i + 3] - b[i + 3]).abs();
        if (delta > worst) worst = delta;
        if (delta > 2) differing++;
      }
      expect(shadow, greaterThan(0), reason: 'the export paints no shadow');
      expect(
        differing,
        lessThanOrEqualTo(maxDiffering),
        reason:
            '$differing shadow pixels differ between the canvas and the '
            'export, the worst by $worst of 255 ($shadow in the export)',
      );
    });
  });

  // #73. The painter turns the shadow's drop back by the layer's rotation, so
  // that the shadow falls down the page as `drawShadow`'s did. That holds only
  // while both surfaces rotate the painter's picture by exactly the layer's
  // rotation afterwards: a bubble turned a quarter turn must still cast its
  // shadow straight down in both.
  testWidgets('a rotated bubble casts its drop shadow down the page', (
    tester,
  ) async {
    await tester.runAsync(() async {
      const frame = Frame(
        id: 'f',
        layers: [
          BubbleLayer(
            id: 'b4',
            name: 'b4',
            shape: BubbleShape.caption,
            fillColor: red,
            strokeColor: Color(0xFF0000FF),
            transform: LayerTransform(
              position: Offset(120, 110),
              rotation: math.pi / 2,
            ),
          ),
        ],
      );
      final export = await rasterizeExport(frame);
      final preview = await rasterizeCanvas(tester, frame);
      for (final (surface, data) in [('export', export), ('canvas', preview)]) {
        // How far the shadow reaches past the red on each side. A shadow that
        // falls down the page reaches as far left as right, and further down
        // than up: 17 px left, 16 right, 6 up and 26 down here (Flutter
        // 3.44). A drop that is not turned back reaches 27 left, 6 right, 16
        // up and 16 down.
        final fill = inkOf(data, (c) => c.r > 0.75 && c.g < 0.25 && c.a > 0.75);
        final shadow = inkOf(
          data,
          (c) => c.r == 0 && c.g == 0 && c.b == 0 && c.a > 0,
        );
        expect(
          fill.count,
          greaterThan(0),
          reason: 'the $surface paints no fill',
        );
        expect(
          shadow.count,
          greaterThan(0),
          reason: 'the $surface paints no shadow',
        );
        final left = fill.box.left - shadow.box.left;
        final right = shadow.box.right - fill.box.right;
        final up = fill.box.top - shadow.box.top;
        final down = shadow.box.bottom - fill.box.bottom;
        expect(
          [right - left, down - up],
          [closeTo(0, 2), greaterThan(15)],
          reason:
              'the shadow in the $surface reaches $left px left, $right right, '
              '$up up and $down down of the fill',
        );
      }
    });
  });
}
