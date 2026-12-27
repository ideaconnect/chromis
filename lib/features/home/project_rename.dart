import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/project.dart';
import '../../core/widgets/name_prompt.dart';
import '../../core/widgets/sm_toast.dart';
import '../../l10n/app_localizations.dart';
import 'project_repository.dart';

/// Renames a saved project in place: dialog → load → copyWith(name) → save.
/// A cancelled or blank dialog keeps the old name. Shared by the Home "Recent"
/// grid and the "All projects" screen.
Future<void> renameProject(
  BuildContext context,
  WidgetRef ref,
  Project project,
) async {
  final l10n = AppLocalizations.of(context);
  // For the refresh at the end: [ref] throws once its screen is gone, and the
  // user can leave All projects while the new name is being written.
  final container = ProviderScope.containerOf(context, listen: false);
  final name = await promptName(
    context,
    title: l10n.renameProject,
    initial: project.name,
    hint: l10n.projectNameHint,
  );
  if (name == null) return;
  final repo = ref.read(projectRepositoryProvider);
  final current = await repo.load(project.id) ?? project;
  try {
    await repo.save(current.copyWith(name: name, updatedAt: DateTime.now()));
  } catch (_) {
    // The repository keeps the new name and tries again (#114).
    if (context.mounted) {
      showSmToast(context, l10n.saveRetrying, ok: false);
    }
  }
  // Also after a failed save: the list has the project as it waits.
  container.invalidate(savedProjectsProvider);
}
