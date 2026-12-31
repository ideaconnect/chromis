import 'dart:typed_data';

import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/platform/platform_services.dart';
import 'package:chromis/core/theme/app_theme.dart';
import 'package:chromis/features/editor/state/editor_controller.dart';
import 'package:chromis/features/export/export_screen.dart';
import 'package:chromis/features/go_pro/iap.dart';
import 'package:chromis/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/surface.dart';

/// The format chips stay live while an export renders, so the format can change
/// under a running one. The file is the one asked for when Save was tapped: its
/// name, its MIME type and its bytes are all of that format (#132).
void main() {
  for (final (chosen, meanwhile, ext, mime) in [
    ('PNG', 'JPG', 'png', 'image/png'),
    ('JPG', 'PNG', 'jpg', 'image/jpeg'),
    ('WebP', 'PNG', 'webp', 'image/webp'),
  ]) {
    testWidgets('$chosen at Save, $meanwhile tapped while it renders', (
      tester,
    ) async {
      setSurface(tester, const Size(412, 915));
      final platform = _RecordingPlatform();
      final container = ProviderContainer(
        overrides: [
          isProProvider.overrideWithValue(true),
          platformServicesProvider.overrideWithValue(platform),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(editorControllerProvider.notifier)
          .loadProject(Project.empty(id: 'p'));
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: darkAppTheme,
            home: const ExportScreen(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      await tester.ensureVisible(find.text(chosen));
      await tester.tap(find.text(chosen));
      await tester.pump();
      final save = find.text('Save to device');
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save);
      await tester.pump();
      expect(
        find.byType(CircularProgressIndicator),
        findsOneWidget,
        reason: 'the export is still rendering',
      );

      await tester.tap(find.text(meanwhile));
      await tester.pump();
      expect(
        find.textContaining('px · $meanwhile'),
        findsOneWidget,
        reason: 'the tap changed the format, or this test holds nothing',
      );

      // The render finishes on the real event loop.
      for (var i = 0; i < 200 && platform.saved.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(platform.saved, hasLength(1), reason: 'nothing was saved');
      final file = platform.saved.single;
      expect(file.name, endsWith('.$ext'), reason: 'the name');
      expect(file.mime, mime, reason: 'the type');
      expect(_formatOf(file.bytes), ext, reason: 'the bytes');
    });
  }
}

/// The format the first bytes say, whatever the file is called.
String _formatOf(Uint8List bytes) => switch (bytes) {
  [0x89, 0x50, 0x4E, 0x47, ...] => 'png',
  [0xFF, 0xD8, 0xFF, ...] => 'jpg',
  // "RIFF", four bytes of size, "WEBP".
  [0x52, 0x49, 0x46, 0x46, _, _, _, _, 0x57, 0x45, 0x42, 0x50, ...] => 'webp',
  _ => 'unknown',
};

class _RecordingPlatform extends PlatformServices {
  final List<({String name, String mime, Uint8List bytes})> saved = [];

  @override
  Future<GallerySaveResult> saveToGallery(
    String fileName,
    String mimeType,
    Uint8List bytes,
  ) async {
    saved.add((name: fileName, mime: mimeType, bytes: bytes));
    return GallerySaveSuccess(fileName);
  }
}
