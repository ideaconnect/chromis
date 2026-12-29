import 'package:flutter/material.dart';

import '../theme/app_tokens.dart';
import '../theme/app_typography.dart';

/// A dim with a spinner and [label], laid over something that cannot be used
/// while work on it runs. It takes every tap that lands on it.
///
/// Give it the size of what it covers: a `Stack` with `StackFit.expand`.
class BusyOverlay extends StatelessWidget {
  const BusyOverlay({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: AppScrim.fill,
      // For the text style: over a whole Scaffold there is no Material above,
      // and Flutter then underlines text in yellow.
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 34,
              height: 34,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                valueColor: AlwaysStoppedAnimation(context.colors.greenLight),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              label,
              style: const TextStyle(
                fontFamily: AppFonts.ui,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: AppScrim.ink,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
