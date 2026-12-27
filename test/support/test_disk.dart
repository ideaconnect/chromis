import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chromis/core/models/project.dart';
import 'package:chromis/core/persistence/atomic_file.dart';
import 'package:chromis/features/home/project_repository.dart';

/// A real disk that can be full, for the `writeFile` of [ProjectRepository].
///
/// It fails below the repository's queue. An override of `save` that throws
/// never reaches what the repository does about a write that failed.
class TestDisk {
  /// While set, a write throws what a full disk throws.
  bool full = false;

  /// While set and not completed, writes wait here before they do anything, and
  /// before they look at [full].
  Completer<void>? hold;

  /// The writes past their hold that have not returned. A retry of the
  /// repository has no caller, so this is the only way to wait for one.
  int working = 0;

  /// How many writes found the disk full.
  int refused = 0;

  /// Every project that reached the disk, in order.
  final List<Project> landed = [];

  Future<void> write(File target, String contents) async {
    final hold = this.hold;
    if (hold != null && !hold.isCompleted) await hold.future;
    working++;
    try {
      if (full) {
        refused++;
        throw FileSystemException('No space left on device', target.path);
      }
      await writeFileAtomically(target, contents);
      landed.add(
        Project.fromJson((jsonDecode(contents) as Map).cast<String, dynamic>()),
      );
    } finally {
      working--;
    }
  }
}
