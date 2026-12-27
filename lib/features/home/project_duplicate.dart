import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/project.dart';
import '../../core/widgets/sm_toast.dart';
import '../../l10n/app_localizations.dart';
import 'project_repository.dart';

/// Saves a deep copy of a saved project (`<name> copy`, fresh ids, shared
/// asset files) and refreshes the list. Says so when there is no copy: it could
/// not be written, or the project cannot be read. Shared by the Home "Recent"
/// grid and the "All projects" screen.
Future<void> duplicateProject(
  BuildContext context,
  WidgetRef ref,
  Project project,
) async {
  final l10n = AppLocalizations.of(context);
  // For the refresh at the end: [ref] throws once its screen is gone, and the
  // user can leave All projects while the copy is being written.
  final container = ProviderScope.containerOf(context, listen: false);
  Project? copy;
  try {
    copy = await ref
        .read(projectRepositoryProvider)
        .duplicate(project.id, copyLabel: l10n.copySuffix);
  } catch (_) {
    // Not written, and not tried again: there is no copy.
  }
  if (copy == null && context.mounted) {
    showSmToast(context, l10n.duplicateProjectFailed, ok: false);
  }
  // Also without a copy: a project that cannot be read leaves the list.
  container.invalidate(savedProjectsProvider);
}
