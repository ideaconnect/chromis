import 'package:chromis/features/segmentation/engines/mlkit_segmentation_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// [MlKitSegmentationEngine.maskFromConfidence] is pure and side-effect free -
/// unit-tested directly, no plugin channel involved.
void main() {
  group('maskFromConfidence', () {
    test('maps 0..1 confidences to 8-bit alpha, clamps out-of-range, keeps '
        'width/height and row-major order', () {
      final mask = MlKitSegmentationEngine.maskFromConfidence(
        [0.0, 1.0, 0.5, -0.2, 1.3, 0.25],
        3,
        2,
      );

      expect(mask.width, 3);
      expect(mask.height, 2);
      expect(mask.alpha, [0, 255, 128, 0, 255, 64]);
    });
  });
}
