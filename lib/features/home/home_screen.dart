import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:go_router/go_router.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/router.dart';
import '../../config/ads_config.dart';
import '../../core/models/project.dart';
import '../../core/theme/app_tokens.dart';
import '../../core/theme/app_typography.dart';
import '../../core/widgets/busy_overlay.dart';
import '../../core/widgets/on_screen_only.dart';
import '../../core/widgets/responsive_center.dart';
import '../../core/widgets/sm_toast.dart';
import '../../l10n/app_localizations.dart';
import '../about/about_data.dart';
import '../ads/ads_service.dart';
import '../editor/services/image_import.dart';
import '../editor/state/editor_controller.dart';
import '../editor/widgets/canvas_size_sheet.dart';
import '../go_pro/iap.dart';
import '../grid/grid_templates.dart';
import '../grid/widgets/grid_setup_sheet.dart';
import 'photo_project.dart';
import 'project_delete.dart';
import 'project_duplicate.dart';
import 'project_open.dart';
import 'project_rename.dart';
import 'project_repository.dart';
import 'widgets/app_drawer.dart';
import 'widgets/new_project_sheet.dart';
import 'widgets/project_tile.dart';

/// Home screen: brand header, the "New project" hero action, quickstart chips
/// and a grid of the user's saved projects (from [savedProjectsProvider]).
/// A side [AppDrawer] hosts navigation + Go Pro; [_HomeAdBanner] is the ad slot
/// pinned to the bottom for free users.
class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  /// How many recent projects the Home grid shows before "See all". The grid is
  /// shrink-wrapped (non-lazy), so it must stay small - otherwise every saved
  /// project's thumbnail decodes up front. The full list lives in All projects.
  static const _recentCount = 6;

  /// Whether photos picked here are on their way into a new project. Home is
  /// covered meanwhile: it would look idle, and a tap would open something else.
  bool _importing = false;

  /// For the end of an import: `ref` throws once this screen is gone, and the
  /// photos still have to be saved and listed.
  late final ProviderContainer _container;

  /// How long after an empty answer [_askForLostPick] asks once more. The photo
  /// is stored only after the app is at the front again: 0.2 to 0.7 s after, for
  /// one to five photos on an emulator (#123).
  static const _askAgainAfter = Duration(seconds: 2);

  /// Asks for a lost pick when the app comes to the front. Null once there was an
  /// answer, and nothing is asked any more.
  AppLifecycleListener? _toFront;
  Timer? _askAgain;

  @override
  void initState() {
    super.initState();
    _container = ProviderScope.containerOf(context, listen: false);
    _toFront = AppLifecycleListener(onResume: _askForLostPick);
    // Not here: the texts cannot be read yet.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_askForLostPick());
    });
  }

  @override
  void dispose() {
    _stopAsking();
    super.dispose();
  }

  /// "New project" asks what kind of document first, then branches to the
  /// canvas-size sheet or the Photo Grid setup.
  Future<void> _newProject() async {
    final mode = await showNewProjectModeSheet(context);
    if (mode == null || !mounted) return;
    if (mode == NewProjectMode.grid) return _newGridProject();

    final size = await showCanvasSizeSheet(
      context,
      title: AppLocalizations.of(context).newProject,
    );
    if (size == null || !mounted) return;
    final project = Project.empty(
      id: 'pe_${DateTime.now().microsecondsSinceEpoch}',
      name: AppLocalizations.of(context).untitledProject,
      width: size.width,
      height: size.height,
      createdAt: DateTime.now(),
    );
    ref.read(editorControllerProvider.notifier).loadProject(project);
    // Don't persist yet - the editor auto-saves on the first real edit, so an
    // abandoned blank project never litters Recent.
    unawaited(context.pushNamed(Routes.editor));
  }

  /// Creates a collage: pick the count/layout/size, then fill the whole grid
  /// from one trip to the gallery. Cancelling the picker still opens the
  /// editor on an empty collage - its cells are the invitation to add photos.
  Future<void> _newGridProject() async {
    final setup = await showGridSetupSheet(context);
    if (setup == null || !mounted) return;
    await _import((loadId) async {
      final l10n = AppLocalizations.of(context);
      List<String> picked;
      try {
        picked = await ref
            .read(imageImportServiceProvider)
            .pickMultipleFromGallery(limit: setup.grid.cellCount);
      } catch (_) {
        // Permission denied, no picker, no room: open it empty.
        picked = const [];
        if (mounted) showSmToast(context, l10n.importPhotoFailed, ok: false);
      }
      final project = collageFromPhotos(
        [
          for (final path in picked.take(setup.grid.cellCount))
            await _measured(path),
        ],
        grid: setup.grid,
        width: setup.width,
        height: setup.height,
        name: l10n.untitledProject,
        photoLabel: l10n.photoLayerDefault,
      );
      await _openNew(project, loadId: loadId);
    });
  }

  /// Starts a project FROM a photo: the canvas takes the photo's pixel size and
  /// the photo fills it. (The other start, [_newProject], keeps its fixed size.)
  Future<void> _openPhoto() => _import((loadId) async {
    final l10n = AppLocalizations.of(context);
    String? path;
    try {
      path = await ref.read(imageImportServiceProvider).pickFromGallery();
    } catch (_) {
      if (mounted) showSmToast(context, l10n.importPhotoFailed, ok: false);
    }
    if (path == null) return;
    final project = projectFromPhoto(
      await _measured(path),
      name: l10n.untitledProject,
      photoLabel: l10n.photoLayerDefault,
    );
    await _openNew(project, loadId: loadId);
  });

  /// Asks for photos that were picked or taken while Android had ended the app
  /// (#123), and opens them. Nearly always there are none.
  ///
  /// Not only at the start: the system photo picker is a sheet, so Android starts
  /// the app again behind it, before the user has picked anything. And each time
  /// once more after [_askAgainAfter], with [since], the open document of the
  /// first question.
  Future<void> _askForLostPick([int? since]) async {
    final l10n = AppLocalizations.of(context);
    final loadId = since ?? ref.read(editorControllerProvider).loadId;
    final List<String> paths;
    try {
      paths = await ref
          .read(imageImportServiceProvider)
          .recoverLostPick(limit: kMaxGridPhotos);
    } catch (_) {
      _stopAsking();
      if (mounted) showSmToast(context, l10n.importPhotoFailed, ok: false);
      return;
    }
    if (paths.isNotEmpty) {
      _stopAsking();
      return _openLostPick(paths, l10n: l10n, loadId: loadId);
    }
    if (since != null || _toFront == null) return;
    _askAgain?.cancel();
    _askAgain = Timer(_askAgainAfter, () => _askForLostPick(loadId));
  }

  void _stopAsking() {
    _askAgain?.cancel();
    _toFront?.dispose();
    _toFront = null;
  }

  /// Makes a project of the photos at [paths]: of one as [_openPhoto] does, of
  /// several as [_newGridProject] does. The user asked for them before this start,
  /// so Home is not covered meanwhile and stays usable, and [_openNew] asks more
  /// before it opens the editor. Not an [_import]: that would drop the photos
  /// while another one runs.
  Future<void> _openLostPick(
    List<String> paths, {
    required AppLocalizations l10n,
    required int loadId,
  }) async {
    final photos = [for (final path in paths) await _measured(path)];
    final project = photos.length == 1
        ? projectFromPhoto(
            photos.single,
            name: l10n.untitledProject,
            photoLabel: l10n.photoLayerDefault,
          )
        : collageFromPhotos(
            photos,
            grid: defaultGridSpec(photos.length),
            width: Project.defaultCanvasWidth,
            height: Project.defaultCanvasHeight,
            name: l10n.untitledProject,
            photoLabel: l10n.photoLayerDefault,
          );
    await _openNew(project, loadId: loadId, asked: false);
  }

  Future<ImportedPhoto> _measured(String path) async =>
      (path: path, pixels: await decodeImageSize(path));

  /// Runs [flow], which picks photos and makes a project of them, with Home
  /// covered from the tap to the end, whatever the end is. [flow] gets the
  /// document that is open now, for [_openNew].
  Future<void> _import(Future<void> Function(int loadId) flow) async {
    // A second tap before the cover is up. The import service would answer it
    // with null at once, and its end would uncover Home under the first one.
    if (_importing) return;
    setState(() => _importing = true);
    try {
      await flow(ref.read(editorControllerProvider).loadId);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  /// The last step of an import: saves [project], and opens it if [loadId] is
  /// still the open document. If something else was opened meanwhile, that one
  /// is left alone and the new project is only listed on Home (#122).
  ///
  /// Photos that the user has not [asked] for since the app started (#123) open
  /// only over an idle Home as well: not over another screen or a sheet, and not
  /// under an import that is running.
  Future<void> _openNew(
    Project project, {
    required int loadId,
    bool asked = true,
  }) async {
    // Persist as soon as there are photos in it. The editor only auto-saves on
    // an edit made while IT is on screen, and these photos were placed before
    // it mounted - so backing straight out of a fresh collage used to lose it,
    // photos and all. An empty collage is still left unsaved, like a blank
    // canvas: nothing has been chosen yet.
    final photos = project.currentFrame.layers;
    if (photos.isNotEmpty) await _persist(project);
    // Asked after the last await, and the same question as in [openProject]:
    // loading would replace the other project under its mounted editor.
    if (!mounted) return;
    if (ref.read(editorControllerProvider).loadId != loadId) return;
    if (!asked &&
        (_importing || !(ModalRoute.of(context)?.isCurrent ?? false))) {
      return;
    }
    ref.read(editorControllerProvider.notifier)
      ..loadProject(project)
      ..selectLayer(photos.lastOrNull?.id);
    unawaited(context.pushNamed(Routes.editor));
  }

  /// Saves [project] and refreshes Home's list. A save that fails does not keep
  /// the user out of the editor: the repository tries it again (#114), so it is
  /// only reported here.
  Future<void> _persist(Project project) async {
    try {
      await _container.read(projectRepositoryProvider).save(project);
    } catch (_) {
      if (mounted) {
        showSmToast(
          context,
          AppLocalizations.of(context).saveRetrying,
          ok: false,
        );
      }
    }
    // Also after a failed save: the list has the project as it waits, and a
    // later try that lands refreshes nothing.
    _container.invalidate(savedProjectsProvider);
  }

  Future<void> _deleteProject(
    BuildContext context,
    WidgetRef ref,
    Project project,
  ) => confirmAndDeleteProject(context, ref, project);

  @override
  Widget build(BuildContext context) {
    // The cover lies over the whole Scaffold: the drawer opens with a swipe from
    // the edge as well, and the ad slot has a link. The Stack is always there,
    // or the cover would rebuild the Scaffold and the banner ask for a new ad.
    return Stack(
      fit: StackFit.expand,
      children: [
        _page(context),
        if (_importing)
          // Without it a screen reader still reaches what is covered.
          BlockSemantics(
            child: BusyOverlay(label: AppLocalizations.of(context).working),
          ),
      ],
    );
  }

  Widget _page(BuildContext context) {
    final tokens = context.tokens;
    final l10n = AppLocalizations.of(context);
    final projectsAsync = ref.watch(savedProjectsProvider);

    return Scaffold(
      drawer: const AppDrawer(),
      bottomNavigationBar: const _HomeAdBanner(),
      body: SafeArea(
        // A tablet gets a wider column and one more recent per row; a phone is
        // untouched (the gate is shortestSide, so a landscape phone is still a
        // phone). 840 rather than the full width because the two start cards
        // are single-row heroes - much wider and they read as stretched bands.
        child: ResponsiveCenter(
          maxWidth: isTabletWidth(context) ? 840 : 560,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
            children: [
              const _Header(),
              const SizedBox(height: 18),
              // Side by side on a tablet: stacked, each is an 800-wide band
              // with a 48px icon stranded at the left end, and the pair costs
              // a third of the fold. A phone keeps them stacked - at 372 wide
              // there is no room for two.
              if (isTabletWidth(context))
                // Not IntrinsicHeight: it measures a Text at its INTRINSIC
                // width, so a subtitle that wraps at the real (halved) width
                // overflows the height it reserved. Letting each card size
                // itself costs nothing - they are identical until something
                // wraps, and then uneven beats an overflow stripe.
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: _StartCard(
                        icon: Icons.add,
                        title: l10n.newProject,
                        subtitle: l10n.homeNewProjectSubtitle,
                        onTap: _newProject,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _StartCard(
                        icon: Icons.photo_library_outlined,
                        title: l10n.homeOpenPhoto,
                        subtitle: l10n.homeOpenPhotoSubtitle,
                        onTap: _openPhoto,
                      ),
                    ),
                  ],
                )
              else ...[
                _StartCard(
                  icon: Icons.add,
                  title: l10n.newProject,
                  subtitle: l10n.homeNewProjectSubtitle,
                  onTap: _newProject,
                ),
                const SizedBox(height: 12),
                _StartCard(
                  icon: Icons.photo_library_outlined,
                  title: l10n.homeOpenPhoto,
                  subtitle: l10n.homeOpenPhotoSubtitle,
                  onTap: _openPhoto,
                ),
              ],
              const SizedBox(height: 22),
              // The header yields, the count does not - same rule as
              // LabeledSlider. Both were unconstrained in a spaceBetween Row,
              // so "RECIENTES" beside "12 proyectos" ran off the edge as soon
              // as the text scale went up. The count is the information and
              // the tap target for All projects, so it stays whole.
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.homeRecent,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: AppFonts.ui,
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.5,
                        color: context.colors.textMuted,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: () => context.pushNamed(Routes.allProjects),
                    behavior: HitTestBehavior.opaque,
                    child: Text(
                      // Pluralised in the ARB: "1 project" vs "5 projects",
                      // and Polish has a third form for 2-4.
                      l10n.projectCount(
                        projectsAsync.asData?.value.length ?? 0,
                      ),
                      style: TextStyle(
                        fontFamily: AppFonts.ui,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: context.colors.textMuted,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              projectsAsync.when(
                loading: () => const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(child: CircularProgressIndicator()),
                ),
                error: (_, _) => const _EmptyRecent(),
                data: (projects) => projects.isEmpty
                    ? const _EmptyRecent()
                    : GridView.count(
                        crossAxisCount: isTabletWidth(context) ? 3 : 2,
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        mainAxisSpacing: 14,
                        crossAxisSpacing: 14,
                        childAspectRatio: 0.82,
                        children: [
                          for (final p in projects.take(_recentCount))
                            ProjectTile(
                              project: p,
                              radius: tokens.radiusCard,
                              onTap: () => openProject(context, ref, p),
                              onRename: () => renameProject(context, ref, p),
                              onDuplicate: () =>
                                  duplicateProject(context, ref, p),
                              onDelete: () => _deleteProject(context, ref, p),
                            ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.homeTitle,
                style: TextStyle(
                  fontFamily: AppFonts.display,
                  fontWeight: FontWeight.w700,
                  fontSize: 22,
                  height: 1,
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                l10n.homeTagline,
                style: TextStyle(
                  fontFamily: AppFonts.ui,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: context.colors.textMuted,
                ),
              ),
            ],
          ),
        ),
        const _DiscordButton(),
        const SizedBox(width: 8),
        const _HamburgerButton(),
      ],
    );
  }
}

/// Community Discord button - a circular icon button matching the menu button,
/// sitting just left of it in the Home header. Opens the invite in the Discord
/// app or the browser.
class _DiscordButton extends StatelessWidget {
  const _DiscordButton();

  Future<void> _open() async {
    try {
      await launchUrl(
        Uri.parse(AboutInfo.discordUrl),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      // Nothing else to do on Home if there is no handler for the link.
    }
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: AppLocalizations.of(context).homeJoinDiscord,
      child: InkWell(
        onTap: () => unawaited(_open()),
        customBorder: const CircleBorder(),
        child: Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: context.colors.chipSurface,
            shape: BoxShape.circle,
            border: Border.all(color: context.colors.border, width: 1.5),
          ),
          child: SvgPicture.string(
            _discordSvg,
            width: 20,
            height: 20,
            colorFilter: ColorFilter.mode(
              context.colors.textSecondary,
              BlendMode.srcIn,
            ),
          ),
        ),
      ),
    );
  }
}

/// Discord's brand logo, used solely to link to our community server per
/// Discord's brand guidelines (not part of a licensed icon set).
const String _discordSvg =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 512">'
    '<path d="M524.531,69.836a1.5,1.5,0,0,0-.764-.7A485.065,485.065,0,0,0,'
    '404.081,32.03a1.816,1.816,0,0,0-1.923.91,337.461,337.461,0,0,0-14.9,'
    '30.6,447.848,447.848,0,0,0-134.426,0,309.541,309.541,0,0,0-15.135-30.6,'
    '1.89,1.89,0,0,0-1.924-.91A483.689,483.689,0,0,0,116.085,69.14a1.712,'
    '1.712,0,0,0-.788.676C39.068,183.651,18.186,294.69,28.43,404.354a2.016,'
    '2.016,0,0,0,.765,1.375A487.666,487.666,0,0,0,176.02,479.918a1.9,1.9,0,'
    '0,0,2.063-.676A348.2,348.2,0,0,0,208.12,430.4a1.86,1.86,0,0,0-1.019-'
    '2.588,321.173,321.173,0,0,1-45.868-21.853,1.885,1.885,0,0,1-.185-3.126'
    'c3.082-2.309,6.166-4.711,9.109-7.137a1.819,1.819,0,0,1,1.9-.256c96.229,'
    '43.917,200.41,43.917,295.5,0a1.812,1.812,0,0,1,1.924.233c2.944,2.426,'
    '6.027,4.851,9.132,7.16a1.884,1.884,0,0,1-.162,3.126,301.407,301.407,0,'
    '0,1-45.89,21.83,1.875,1.875,0,0,0-1,2.611,391.055,391.055,0,0,0,30.014,'
    '48.815,1.864,1.864,0,0,0,2.063.7A486.048,486.048,0,0,0,610.7,405.729a'
    '1.882,1.882,0,0,0,.765-1.352C623.729,277.594,590.933,167.465,524.531,'
    '69.836ZM222.491,337.58c-28.972,0-52.844-26.587-52.844-59.239S193.056,'
    '219.1,222.491,219.1c29.665,0,53.306,26.82,52.843,59.239C275.334,'
    '310.993,251.924,337.58,222.491,337.58Zm195.38,0c-28.971,0-52.843-'
    '26.587-52.843-59.239S388.437,219.1,417.871,219.1c29.667,0,53.307,26.82,'
    '52.844,59.239C470.715,310.993,447.538,337.58,417.871,337.58Z"/></svg>';

class _HamburgerButton extends StatelessWidget {
  const _HamburgerButton();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: AppLocalizations.of(context).menu,
      child: InkWell(
        onTap: () => Scaffold.of(context).openDrawer(),
        customBorder: const CircleBorder(),
        child: Container(
          width: 40,
          height: 40,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: context.colors.chipSurface,
            shape: BoxShape.circle,
            border: Border.all(color: context.colors.border, width: 1.5),
          ),
          child: Icon(
            Icons.menu,
            size: 20,
            color: context.colors.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// A start-a-project CTA - a dashed cyan border over a subtle cyan-tint
/// gradient, a filled cyan icon tile, a title and a subtitle. Used for both
/// "New blank project" and "Open a photo".
class _StartCard extends StatelessWidget {
  const _StartCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      foregroundPainter: _DashedBorderPainter(
        color: context.colors.cyan.withValues(alpha: 0.42),
        radius: 18,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              context.colors.cyan.withValues(alpha: 0.12),
              context.colors.cyan.withValues(alpha: 0.03),
            ],
          ),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: context.colors.cyan,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Icon(icon, size: 26, color: context.colors.onAccent),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontFamily: AppFonts.display,
                            fontWeight: FontWeight.w700,
                            fontSize: 16,
                            color: Theme.of(context).colorScheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          subtitle,
                          style: TextStyle(
                            fontFamily: AppFonts.ui,
                            fontSize: 12,
                            color: context.colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Strokes a dashed rounded-rectangle border (Flutter has no built-in one).
class _DashedBorderPainter extends CustomPainter {
  _DashedBorderPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    const dash = 6.0, gap = 5.0;
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(radius),
    );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final metric in (Path()..addRRect(rrect)).computeMetrics()) {
      var d = 0.0;
      while (d < metric.length) {
        final len = math.min(dash, metric.length - d);
        canvas.drawPath(metric.extractPath(d, d + len), paint);
        d += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter old) =>
      old.color != color || old.radius != radius;
}

class _EmptyRecent extends StatelessWidget {
  const _EmptyRecent();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(vertical: 44, horizontal: 20),
      decoration: BoxDecoration(
        color: context.colors.card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: context.colors.borderFaint),
      ),
      child: Column(
        children: [
          Icon(Icons.auto_awesome, size: 34, color: context.colors.cyan),
          const SizedBox(height: 12),
          Text(
            l10n.noProjectsYet,
            style: TextStyle(
              fontFamily: AppFonts.display,
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: context.colors.textPrimary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            l10n.homeEmptyHint,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: AppFonts.ui,
              fontSize: 12.5,
              color: context.colors.textMuted,
            ),
          ),
        ],
      ),
    );
  }
}

/// Home's bottom ad slot: a real AdMob banner with a "Remove ads →" link to Go
/// Pro. Renders nothing for Pro users.
class _HomeAdBanner extends ConsumerStatefulWidget {
  const _HomeAdBanner();

  @override
  ConsumerState<_HomeAdBanner> createState() => _HomeAdBannerState();
}

class _HomeAdBannerState extends ConsumerState<_HomeAdBanner> {
  BannerAd? _ad;
  bool _loaded = false;

  /// Debug builds only: why the real unit produced nothing, and whether what is
  /// in the slot came from Google's test unit instead. Null in release, where
  /// the slot just stays empty.
  String? _devStatus;
  bool _devFallback = false;

  late final AdsService _ads = ref.read(adsServiceProvider);

  @override
  void initState() {
    super.initState();
    _ads.canRequestAdsListenable.addListener(_onConsentChanged);
    unawaited(_loadWhenAllowed());
  }

  /// Consent is not decided once. "Ad privacy choices" is two taps away in the
  /// drawer, and the ad gate offers the same form - so withdrawing it has to
  /// take the banner off the screen NOW, and granting it has to put one there
  /// without waiting for a cold start. Neither happened before: the slot read
  /// `canRequestAds` once, at launch.
  void _onConsentChanged() {
    if (!mounted) return;
    // The Pro check is not optional here, and it is easy to miss because the
    // slot is invisible to a Pro user either way: [build] returns an empty box
    // for them, but this State is mounted for EVERY user (the banner is an
    // unconditional `bottomNavigationBar`), so without it a paying user who
    // changed their consent answer put a production banner request on the wire
    // for an ad nobody would ever see. Its sibling [_loadWhenAllowed] checks
    // the same flag twice.
    if (_ads.canRequestAds && !ref.read(isProProvider)) {
      if (_ad == null) _load(AdsConfig.banner);
      return;
    }
    _ad?.dispose();
    setState(() {
      _ad = null;
      _loaded = false;
      _devFallback = false;
      _devStatus = null;
    });
  }

  /// Waits for the UMP consent flow to settle before requesting anything.
  ///
  /// This used to load immediately, gated only on the Pro flag, so on a first
  /// launch in the EEA the banner asked a production unit for an ad while the
  /// consent form was still on screen.
  Future<void> _loadWhenAllowed() async {
    if (ref.read(isProProvider)) return; // Pro: never request an ad
    await _ads.consentSettled;
    if (!mounted || ref.read(isProProvider) || !_ads.canRequestAds) return;
    _load(AdsConfig.banner);
  }

  void _load(String unitId) {
    final ad = BannerAd(
      adUnitId: unitId,
      size: AdSize.banner,
      request: const AdRequest(),
      listener: BannerAdListener(
        onAdLoaded: (loaded) {
          // A load can land after consent was withdrawn, which nulls [_ad]
          // out from under it. Putting that ad on screen would show an ad to
          // someone who just turned ads off.
          if (!mounted || !identical(_ad, loaded)) {
            loaded.dispose();
            return;
          }
          setState(() => _loaded = true);
        },
        onAdFailedToLoad: (ad, error) {
          final current = identical(_ad, ad);
          ad.dispose();
          if (!current) return; // superseded; not this slot's business
          _ad = null; // avoid a second dispose() when the widget is disposed
          // The slot hides itself when there is no ad, so a banner that never
          // loads is completely silent - no placeholder, no log, nothing to
          // tell "Pro user" apart from "this failed". Say why. Code 3 is no
          // fill, which on a dev phone usually just means the device is not in
          // AdsConfig.testDeviceIds - and on ANY device can mean the console
          // unit itself is not serving.
          debugPrint(
            'Home banner failed to load (code ${error.code} ${error.domain}): '
            '${error.message} [unit $unitId]',
          );
          // Everything past here is the debug diagnostic. A release build ends
          // exactly where it always did: the log line above, and an empty slot.
          if (!kDebugMode || !mounted) return;
          final reason = 'code ${error.code}: ${error.message}';
          // A debug build retries once on Google's always-filling test unit.
          // Not to paper over the failure - the line above already named it,
          // and the badge below keeps saying so for as long as the fallback is
          // what you are looking at - but because "no banner at all" is the one
          // symptom that cannot tell a broken slot from an idle ad unit. With
          // the test unit filling the same slot, it can: a banner means the
          // request path, the consent gate and the layout are all fine and the
          // problem is entirely console-side.
          if (unitId != AdsConfig.testBanner) {
            setState(() {
              _devFallback = true;
              _devStatus = 'real unit $reason';
            });
            _load(AdsConfig.testBanner);
            return;
          }
          setState(() {
            _devStatus = _devFallback
                // Both units failed, so it is not the unit: no network, no
                // Play services, or the SDK never initialised.
                ? '${_devStatus!}; test unit failed too ($reason)'
                : reason;
          });
        },
      ),
    );
    _ad = ad;
    unawaited(ad.load());
  }

  @override
  void dispose() {
    _ads.canRequestAdsListenable.removeListener(_onConsentChanged);
    _ad?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ad = _ad;
    // No slot for Pro users - not even the debug notice below, which would
    // otherwise put an ad-shaped box in front of the one group that paid not to
    // see one.
    if (ref.watch(isProProvider)) return const SizedBox.shrink();
    if (!_loaded || ad == null) {
      // Nothing to show yet (still loading, or no fill). Release keeps the slot
      // collapsed rather than pinning a stuck "Ad" placeholder to the bottom;
      // a debug build says what went wrong instead of vanishing.
      final status = _devStatus;
      if (!kDebugMode || status == null) return const SizedBox.shrink();
      return _chrome(
        showRemoveAds: false,
        child: _DevAdNotice('No banner - $status'),
      );
    }
    return _chrome(
      // An unlabelled test ad in a dev build is worse than an empty slot: it
      // looks like proof the real unit works.
      devBadge: kDebugMode && _devFallback
          ? 'TEST UNIT · ${_devStatus!}'
          : null,
      // The slot keeps its size while Home is covered; only the platform
      // view goes, so the ad is not rendering behind the editor (#67).
      child: SizedBox(
        width: ad.size.width.toDouble(),
        height: ad.size.height.toDouble(),
        child: OnScreenOnly(child: AdWidget(ad: ad)),
      ),
    );
  }

  /// The slot itself: the card, its column cap, and the Go Pro link above it.
  Widget _chrome({
    required Widget child,
    bool showRemoveAds = true,
    String? devBadge,
  }) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
        // Capped to the same column the page body uses. As the Scaffold's
        // bottomNavigationBar this gets a TIGHT full-width constraint, so
        // uncapped the card became a screen-wide empty panel with a 320x50 ad
        // marooned in the middle and the "Remove ads" link stranded in the far
        // corner, hundreds of px from the content it belongs to.
        //
        // Align with heightFactor 1, NOT ResponsiveCenter: its Center expands
        // to the height it is offered, and a bottomNavigationBar is offered the
        // whole screen - which swallowed the page and left the ad floating in
        // the middle of it.
        child: Align(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 4, right: 2),
                  child: Row(
                    children: [
                      if (devBadge != null)
                        Expanded(child: _DevAdNotice(devBadge, inline: true)),
                      const Spacer(),
                      if (showRemoveAds)
                        GestureDetector(
                          onTap: () => context.pushNamed(Routes.goPro),
                          behavior: HitTestBehavior.opaque,
                          child: Text(
                            AppLocalizations.of(context).removeAdsArrow,
                            style: TextStyle(
                              fontFamily: AppFonts.ui,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: context.colors.textSecondary,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Container(
                  height: 52,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: context.colors.card,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: context.colors.borderFaint),
                  ),
                  child: child,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Debug-only caption for the ad slot, naming what AdMob said. Never built in a
/// release build - see [_HomeAdBannerState.build].
class _DevAdNotice extends StatelessWidget {
  const _DevAdNotice(this.message, {this.inline = false});

  final String message;

  /// Sits on the badge line above the card rather than filling the card.
  final bool inline;

  @override
  Widget build(BuildContext context) {
    return Text(
      message,
      key: const ValueKey('home-banner-dev-notice'),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      textAlign: inline ? TextAlign.left : TextAlign.center,
      style: TextStyle(
        fontFamily: AppFonts.ui,
        fontSize: inline ? 9 : 10,
        fontWeight: FontWeight.w700,
        height: 1.25,
        color: context.colors.amber,
      ),
    );
  }
}
