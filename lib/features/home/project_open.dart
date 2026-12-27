import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/router.dart';
import '../../core/models/project.dart';
import '../editor/state/editor_controller.dart';
import 'project_repository.dart';

/// Opens a saved project in the editor. Shared by the Home "Recent" grid and
/// the "All projects" screen.
///
/// Asks the repository for the project: its file, or the edits that could not be
/// written yet (#114). [listed], the copy behind the tile, can be the project as
/// it was before the last editing session: the list is refreshed only when an
/// editor is disposed, which is after the transition out of it. Opening that
/// copy lost the session, because the next autosave wrote it over the file
/// (#98). It is only used when the file is missing or unreadable.
Future<void> openProject(
  BuildContext context,
  WidgetRef ref,
  Project listed,
) async {
  final loadId = ref.read(editorControllerProvider).loadId;
  Project? saved;
  try {
    saved = await ref.read(projectRepositoryProvider).load(listed.id);
  } catch (_) {
    // Unreadable: the tile's copy is the best there is.
  }
  if (!context.mounted) return;
  // Another project was opened while this one was read: a second tap, on this
  // tile or another. The first to arrive wins, or two editors would open.
  if (ref.read(editorControllerProvider).loadId != loadId) return;
  ref.read(editorControllerProvider.notifier).loadProject(saved ?? listed);
  unawaited(context.pushNamed(Routes.editor));
}
