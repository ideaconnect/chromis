import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Guards `integration_test/bdd_suite_test.dart` against bit rot: it claims to
/// run every deterministic BDD feature in `integration_test/bdd/` in one
/// binary, so a feature added to that folder and never wired into the suite
/// would otherwise run on no CI and still report green (#88). This reads both
/// sides from disk, the way `about_data_test.dart` reads `pubspec.yaml`.
void main() {
  test('every BDD feature in integration_test/bdd/ is either run from '
      'bdd_suite_test.dart or named as left out on purpose', () {
    final featureFiles =
        Directory('integration_test/bdd')
            .listSync()
            .whereType<File>()
            .map((f) => f.uri.pathSegments.last)
            .where((name) => name.endsWith('_test.dart'))
            .toList()
          ..sort();
    expect(
      featureFiles,
      isNotEmpty,
      reason:
          'integration_test/bdd/*_test.dart listed no files - check the '
          'path',
    );

    // Hardware/ML-dependent: left out of the aggregated binary on purpose,
    // run on its own instead (see the header of
    // integration_test/bdd_suite_test.dart).
    const leftOutOnPurpose = {'editor_ai_test.dart'};
    for (final name in leftOutOnPurpose) {
      expect(
        featureFiles,
        contains(name),
        reason:
            "left out on purpose entry '$name' does not exist in "
            'integration_test/bdd/',
      );
    }

    // Comments stripped first, so a commented-out import or call (the usual
    // way to switch a device test off) does not count as wired in.
    final suite = File(
      'integration_test/bdd_suite_test.dart',
    ).readAsStringSync().replaceAll(RegExp(r'//[^\n]*|/\*[\s\S]*?\*/'), '');
    final imports = <String, String>{};
    for (final m in RegExp(
      r"import 'bdd/([A-Za-z0-9_]+\.dart)' as ([A-Za-z0-9_]+);",
    ).allMatches(suite)) {
      imports[m.group(1)!] = m.group(2)!;
    }
    final calledPrefixes = RegExp(
      r'([A-Za-z0-9_]+)\.main\(\);',
    ).allMatches(suite).map((m) => m.group(1)!).toSet();

    final notImported = <String>[];
    final notCalled = <String>[];
    for (final name in featureFiles) {
      if (leftOutOnPurpose.contains(name)) continue;
      final prefix = imports[name];
      if (prefix == null) {
        notImported.add(name);
      } else if (!calledPrefixes.contains(prefix)) {
        notCalled.add(name);
      }
    }
    expect(
      notImported,
      isEmpty,
      reason:
          'not imported in bdd_suite_test.dart, and not left out on '
          'purpose: ${notImported.join(', ')}',
    );
    expect(
      notCalled,
      isEmpty,
      reason:
          'imported in bdd_suite_test.dart but its main() is never '
          'called: ${notCalled.join(', ')}',
    );

    final leftOutButImported = leftOutOnPurpose
        .where((name) => imports.containsKey(name))
        .toList();
    expect(
      leftOutButImported,
      isEmpty,
      reason:
          'left out on purpose but imported in bdd_suite_test.dart: '
          '${leftOutButImported.join(', ')}',
    );
  });
}
