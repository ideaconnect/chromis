import 'package:chromis/core/models/layer.dart';
import 'package:chromis/features/editor/widgets/bubble_view.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Guards the bubble geometry + caption-fitting helpers shared by the live
/// [BubbleView] and the export renderer (WYSIWYG, #78/#79). The tail-tip and
/// tail-from-local mappers must invert each other inside the clamp bounds, the
/// caption line-cap must stay >= 1, and the auto font-size must clamp between
/// the caller's maxSize and the 6.0 floor.
void main() {
  // The fit helpers lay out real [TextPainter]s (dart:ui), so a binding is
  // required even though we never pump a widget tree.
  TestWidgetsFlutterBinding.ensureInitialized();

  group('kBubbleBaseSize', () {
    test('is the documented 210x168 logical box', () {
      expect(kBubbleBaseSize, const Size(210, 168));
    });
  });

  group('bubbleBodyRect', () {
    test('is the documented 6%/5% inset at 88% x 63%', () {
      const size = Size(300, 200);
      final body = bubbleBodyRect(size);
      expect(body.left, closeTo(size.width * 0.06, 1e-9));
      expect(body.top, closeTo(size.height * 0.05, 1e-9));
      expect(body.width, closeTo(size.width * 0.88, 1e-9));
      expect(body.height, closeTo(size.height * 0.63, 1e-9));
    });

    test('stays fully inside the box for a scaled size', () {
      final size = kBubbleBaseSize * 2.5;
      final body = bubbleBodyRect(size);
      expect(body.left, greaterThanOrEqualTo(0));
      expect(body.top, greaterThanOrEqualTo(0));
      expect(body.right, lessThanOrEqualTo(size.width));
      expect(body.bottom, lessThanOrEqualTo(size.height));
    });
  });

  group('bubbleTailTip / bubbleTailFromLocal round-trip', () {
    // Every tail here lands strictly inside the box AND inside the normalized
    // clamp window, so the two mappers are exact inverses (within fp epsilon).
    const size = kBubbleBaseSize;
    const inBounds = <Offset>[
      Offset(-0.28, 0.86), // the BubbleLayer default tail
      Offset(0, 0),
      Offset(0.5, 0.3),
      Offset(-0.9, 0.9),
      Offset(1.0, -1.0),
    ];

    for (final tail in inBounds) {
      test('tail $tail survives tip -> local -> tail', () {
        final layer = BubbleLayer(id: 'b', name: 'Bubble', tail: tail);
        final back = bubbleTailFromLocal(bubbleTailTip(layer, size), size);
        expect(back.dx, closeTo(tail.dx, 1e-9));
        expect(back.dy, closeTo(tail.dy, 1e-9));
      });
    }

    test('round-trips identically at a larger (scaled) box', () {
      final scaled = kBubbleBaseSize * 3;
      const tail = Offset(0.4, 0.7);
      const layer = BubbleLayer(id: 'b', name: 'Bubble', tail: tail);
      final back = bubbleTailFromLocal(bubbleTailTip(layer, scaled), scaled);
      expect(back.dx, closeTo(tail.dx, 1e-9));
      expect(back.dy, closeTo(tail.dy, 1e-9));
    });
  });

  group('bubbleTailTip clamping', () {
    const size = kBubbleBaseSize;

    test('clamps the tip to the box, not the (smaller) body', () {
      final body = bubbleBodyRect(size);
      const layer = BubbleLayer(id: 'b', name: 'Bubble', tail: Offset(10, 10));
      final tip = bubbleTailTip(layer, size);
      // Tip pinned to the box edges...
      expect(tip.dx, size.width);
      expect(tip.dy, size.height);
      // ...which lie beyond the body rect, proving it is not body-clamped.
      expect(tip.dx, greaterThan(body.right));
      expect(tip.dy, greaterThan(body.bottom));
    });

    test('negative extreme clamps to the box origin', () {
      const layer = BubbleLayer(
        id: 'b',
        name: 'Bubble',
        tail: Offset(-10, -10),
      );
      final tip = bubbleTailTip(layer, size);
      expect(tip.dx, 0);
      expect(tip.dy, 0);
    });

    test('any tail yields a tip within the box bounds', () {
      const tails = [
        Offset(50, 50),
        Offset(-50, -50),
        Offset(3, -3),
        Offset(-0.28, 0.86),
      ];
      for (final t in tails) {
        final tip = bubbleTailTip(
          BubbleLayer(id: 'b', name: 'Bubble', tail: t),
          size,
        );
        expect(tip.dx, inInclusiveRange(0, size.width), reason: 'tail $t');
        expect(tip.dy, inInclusiveRange(0, size.height), reason: 'tail $t');
      }
    });
  });

  group('bubbleCaptionMaxLines', () {
    // A laid-out line of [height] units, as `computeLineMetrics` reports it.
    LineMetrics line(double height) => LineMetrics(
      hardBreak: false,
      ascent: height * 0.75,
      descent: height * 0.25,
      unscaledAscent: height * 0.75,
      height: height,
      width: 10,
      left: 0,
      baseline: height * 0.75,
      lineNumber: 0,
    );

    test('counts the lines whose measured heights fit, from the first', () {
      final lines = [line(11), line(11), line(11)];
      expect(bubbleCaptionMaxLines(lines, 33), 3);
      expect(bubbleCaptionMaxLines(lines, 32.9), 2);
      expect(bubbleCaptionMaxLines(lines, 22), 2);
    });

    // #79. The paragraph rounds each line's height, and the fit decides on
    // the rounded one: the golden's caption fits at 16.625 on 5 lines of 17
    // in the 85.84 box, where 1.05 x 16.625 = 17.46 allowed only 4.
    test('takes the measured heights, not 1.05 x the font size', () {
      final lines = [for (var i = 0; i < 5; i++) line(17)];
      expect(bubbleCaptionMaxLines(lines, 85.84), 5);
    });

    test('never returns below 1 even when a line cannot fit', () {
      expect(bubbleCaptionMaxLines([line(50)], 10), 1);
      expect(bubbleCaptionMaxLines([line(10)], 0), 1);
      expect(bubbleCaptionMaxLines(const [], 10), 1);
    });

    test('is monotonic: more height allows at least as many lines', () {
      final lines = [for (var i = 0; i < 20; i++) line(12.6)];
      final few = bubbleCaptionMaxLines(lines, 60);
      final many = bubbleCaptionMaxLines(lines, 240);
      expect(many, greaterThanOrEqualTo(few));
    });
  });

  group('bubbleFitFontSize', () {
    const family = 'Roboto';

    test('empty text returns maxSize untouched', () {
      expect(
        bubbleFitFontSize(
          text: '',
          fontFamily: family,
          maxSize: 30,
          bounds: const Size(100, 100),
        ),
        30,
      );
    });

    test('blank (whitespace-only) text returns maxSize', () {
      expect(
        bubbleFitFontSize(
          text: '   \n\t',
          fontFamily: family,
          maxSize: 24,
          bounds: const Size(100, 100),
        ),
        24,
      );
    });

    test('empty bounds returns maxSize', () {
      expect(
        bubbleFitFontSize(
          text: 'Hello',
          fontFamily: family,
          maxSize: 18,
          bounds: Size.zero,
        ),
        18,
      );
    });

    test('short text that already fits keeps maxSize', () {
      // A tiny caption in a generous box fits at maxSize -> no shrink.
      expect(
        bubbleFitFontSize(
          text: 'Hi',
          fontFamily: family,
          maxSize: 8,
          bounds: const Size(400, 400),
        ),
        8,
      );
    });

    test('very long text shrinks toward, but not below, the 6.0 floor', () {
      const maxSize = 30.0;
      final size = bubbleFitFontSize(
        text: 'A' * 1000,
        fontFamily: family,
        maxSize: maxSize,
        bounds: const Size(60, 40),
      );
      expect(size, lessThan(maxSize)); // it did not fit at maxSize
      expect(size, greaterThanOrEqualTo(6.0)); // never below the floor
    });

    test('roomier bounds never yield a smaller font for the same text', () {
      const text = 'The quick brown fox jumps over the lazy dog again';
      const maxSize = 40.0;
      final tight = bubbleFitFontSize(
        text: text,
        fontFamily: family,
        maxSize: maxSize,
        bounds: const Size(60, 50),
      );
      final roomy = bubbleFitFontSize(
        text: text,
        fontFamily: family,
        maxSize: maxSize,
        bounds: const Size(400, 400),
      );
      expect(roomy, greaterThanOrEqualTo(tight));
      expect(roomy, lessThanOrEqualTo(maxSize));
    });
  });

  // The editor draws a bubble at the canvas-on-screen scale - about 0.1 for a
  // photo-sized canvas on a phone - and the export at the output scale. The
  // fit used to run in painter pixels, so its 6.0 floor was a larger share of
  // a smaller box (#77). Then the caption was laid out at the base fit times
  // the scale, where the paragraph rounds each line's height to a whole
  // pixel: at 0.1 #77's caption stood 7.0 px tall for the export's 7.7, and
  // at some scales it outgrew the box it was fitted to (#79). These pump
  // `BubbleView` itself, because a test of the fit helper alone stays green
  // while the widget keeps a call of its own.
  group('BubbleView caption fit', () {
    // Both at the default Size, 26. The first does not fit at it and shrinks.
    const long = BubbleLayer(
      id: 'b',
      name: 'Bubble',
      text:
          'this caption is far too long to fit in the bubble at its chosen '
          'size so the auto fit has to shrink it',
    );
    const short = BubbleLayer(id: 'b', name: 'Bubble', text: 'Hi there pal');
    const scales = [1.0, 0.25, 0.1, 0.06];

    // The paragraph's height in base units: 7 lines of 11 at the long
    // caption's fit, 3 of 27 for the short one at its Size.
    for (final (layer, height) in const [(long, 77.0), (short, 81.0)]) {
      testWidgets(
        '"${layer.text}" lays out the same paragraph at every scale',
        (tester) async {
          final seen = <double, ({Rect rect, int? maxLines})>{};
          for (final scale in scales) {
            await pumpBubble(tester, layer, scale);
            seen[scale] = (
              rect: captionInBaseUnits(tester, scale),
              maxLines: tester.widget<Text>(find.byType(Text)).maxLines,
            );
          }
          final first = seen[1.0]!.rect;
          expect(
            first.height,
            closeTo(height, 0.5),
            reason: 'the paragraph at scale 1: $first',
          );
          for (final MapEntry(key: scale, value: (:rect, maxLines: _))
              in seen.entries) {
            expect(
              [rect.left, rect.top, rect.right, rect.bottom],
              [
                closeTo(first.left, 0.5),
                closeTo(first.top, 0.5),
                closeTo(first.right, 0.5),
                closeTo(first.bottom, 0.5),
              ],
              reason: 'the paragraph in base units at $scale: $seen',
            );
            expect(
              rect.left >= kBubbleCaptionRect.left - 1e-3 &&
                  rect.top >= kBubbleCaptionRect.top - 1e-3 &&
                  rect.right <= kBubbleCaptionRect.right + 1e-3 &&
                  rect.bottom <= kBubbleCaptionRect.bottom + 1e-3,
              isTrue,
              reason:
                  'the paragraph at $scale, $rect, leaves the caption box '
                  '$kBubbleCaptionRect',
            );
          }
          expect(
            {for (final fit in seen.values) fit.maxLines},
            hasLength(1),
            reason: 'the line cap by scale: $seen',
          );
        },
      );
    }
  });

  // #79. The cap was floor(height / (1.05 x size)), while the fit decides on
  // the paragraph's own line heights, which it rounds: the golden's long
  // caption fits at 16.625 on 5 lines of 17 (85 of the box's 85.84), and the
  // cap of 4 cut its last line with an ellipsis on every surface.
  group('BubbleView caption cap', () {
    testWidgets('a caption that fits keeps every line', (tester) async {
      const layer = BubbleLayer(
        id: 'b',
        name: 'Bubble',
        text: 'the quick brown fox jumps over the lazy dog',
      );
      final fit = bubbleCaptionFit(layer);
      final tp = TextPainter(
        text: TextSpan(
          text: layer.text,
          style: TextStyle(
            fontFamily: layer.fontFamily,
            fontSize: fit.fontSize,
            height: 1.05,
            fontWeight: FontWeight.w700,
          ),
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: kBubbleCaptionRect.width);
      final lines = tp.computeLineMetrics().length;
      final height = tp.height;
      tp.dispose();
      expect(fit.fontSize, lessThan(layer.fontSize), reason: 'it shrinks');
      expect(height, lessThanOrEqualTo(kBubbleCaptionRect.height));
      expect(lines, 5);
      expect(fit.maxLines, greaterThanOrEqualTo(lines));
      for (final scale in const [1.0, 0.1]) {
        await pumpBubble(tester, layer, scale);
        expect(
          tester
              .renderObject<RenderParagraph>(find.byType(RichText))
              .didExceedMaxLines,
          isFalse,
          reason: 'the caption is cut at $scale',
        );
      }
    });

    testWidgets('a caption too long for the floor stays capped in the box', (
      tester,
    ) async {
      final layer = BubbleLayer(
        id: 'b',
        name: 'Bubble',
        text: List.filled(40, 'far too long').join(' '),
      );
      final fit = bubbleCaptionFit(layer);
      expect(fit.fontSize, 6.0, reason: 'it does not fit even at the floor');
      final caps = <int?>{};
      for (final scale in const [1.0, 0.25, 0.1, 0.06]) {
        await pumpBubble(tester, layer, scale);
        final text = tester.widget<Text>(find.byType(Text));
        final paragraph = tester.renderObject<RenderParagraph>(
          find.byType(RichText),
        );
        expect(text.overflow, TextOverflow.ellipsis);
        expect(
          paragraph.didExceedMaxLines,
          isTrue,
          reason: 'the caption is not capped at $scale',
        );
        expect(
          paragraph.textSize.height,
          lessThanOrEqualTo(paragraph.constraints.maxHeight),
          reason: 'the capped paragraph outgrows its box at $scale',
        );
        caps.add(text.maxLines);
      }
      expect(caps, {fit.maxLines});
    });
  });
}

Future<void> pumpBubble(WidgetTester tester, BubbleLayer layer, double scale) =>
    tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: BubbleView(layer: layer, scale: scale),
        ),
      ),
    );

/// The caption paragraph's box in base units: its rect on screen, which
/// includes any scaling, from the bubble's corner and divided by [scale].
Rect captionInBaseUnits(WidgetTester tester, double scale) {
  final bubble = tester.getRect(find.byType(BubbleView));
  final caption = tester.getRect(find.byType(RichText));
  return Rect.fromLTRB(
    (caption.left - bubble.left) / scale,
    (caption.top - bubble.top) / scale,
    (caption.right - bubble.left) / scale,
    (caption.bottom - bubble.top) / scale,
  );
}
