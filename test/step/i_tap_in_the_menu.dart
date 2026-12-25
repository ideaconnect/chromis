import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '_e2e_support.dart';

/// Usage: I tap {'New project'} in the menu
///
/// For a menu entry whose label is also on the screen behind the open drawer:
/// `I tap` takes the first match on the whole screen, which is that one.
Future<void> iTapInTheMenu(WidgetTester tester, String param1) async {
  final entry = find.descendant(
    of: find.byType(Drawer),
    matching: find.text(param1),
  );
  await revealFinder(tester, entry);
  await scrollIntoView(tester, entry);
  await tester.tap(entry);
  await settle(tester);
}
