# Test Plan - Chromis

Extensive coverage across **all features and all paths**, derived from a full
codebase survey. Organized into three tiers by how a test must run.

## Tiers

| Tier | Where it runs | Command | In this pass |
|---|---|---|---|
| **1. Host unit/widget** | Host VM (no device) | `flutter test test/` | **Write + run green now** |
| **2. On-device BDD** | Real Android device | `./e2e.ps1` | **Write now, run on device later** (per instruction) |
| **3. Manual-only** | Human + real hardware | - | Documented, not automated |

Finder conventions (Tier 2): the app has almost no `Key`s, so `find.text('<label>')`
is the primary finder (`GradientButton`/`PillChip`/`dockButton` all render a visible
`Text`). Toasts (`showSmToast`) are transient (~1.5s) - assert app/provider **state**
rather than toast text where possible. `pumpAndSettle` hangs (splash spinner / banner
slot) → use the fixed-frame `settle(tester)` helper.

---

## Tier 1 - Host unit/widget tests (device-free)

Runnable now with `flutter test test/`. None require a real image file (the
`EditorController` never opens `assetPath` - a fake path string suffices);
persistence uses an injected temp `baseDir`; plugin-backed classes use fakes.

### 1.1 Models - `test/models/`
- **`layer_test.dart`** - `ImageLayer`/`TextLayer`/`BubbleLayer`:
  `copyWith` per field; `toJson`→`fromJson` round-trip (incl. `crop` list,
  `outlineColor`/`color`/`fill`/`stroke`/`text` colors via `toARGB32`, bubble
  `shape.name`, `tailDx/Dy`); `fromJson` defaults (missing visible/opacity/
  adjustments/outline → identity; `_cropFromJson` missing/invalid → full rect;
  bubble unknown shape → `speech`); `copyWith(clearMask:true)` wins over
  `maskPath`; `isCropped`/`hasOutline`; `==`/`hashCode` sensitivity (cropRect,
  adjustments, transform, colors, maskPath); `Layer.fromJson` dispatch + unknown
  type → `FormatException`.
- **`project_test.dart`** - `Project.empty` clamps dims (8→16, 10000→8192) and
  sets one frame; `canvasCenter`/`canvasAspect`/`safeFrameIndex` clamp; JSON
  round-trip incl. ISO dates; migration: v1 (no version/dims) → 512² legacy;
  `version>schemaVersion` → `FormatException`; `fps` clamp; bad dates → null;
  the min/max/default constants.
- **`frame_test.dart`** - `copyWith`, JSON round-trip mixed layers, order-
  sensitive `==`/`hashCode`, default `const []`.
- **`layer_transform_test.dart`** - `identity`, `copyWith`, JSON round-trip,
  `==`/`hashCode`, `fromJson` requires all keys.
- **`image_adjustments_test.dart`** - `identity`/`isIdentity`, `copyWith`, JSON
  round-trip + defaults, `==`/`hashCode`.

### 1.2 Rendering - `test/rendering/color_matrix_test.dart`
`ColorMatrix.identity`; `brightness(1)`/`contrast(1)`/`saturation(1)`/`hueRotate(0)`
≈ identity; `contrast` translation `t=127.5*(1-c)`; `saturation(0)` = Rec.709
greyscale rows; `multiply(identity, m)==m`; `ImageAdjustmentsMatrix.toColorMatrix`
identity short-circuit + fixed compose order (brightness∘contrast∘saturation∘hue).

### 1.3 Mask pipeline - `test/segmentation/`
- **`alpha_mask_test.dart`** - constructor asserts; `filled` clamps 0..255;
  `empty` all-0; `at(x,y)` row-major; `coverage(cutoff)` fraction; `copyWith`;
  `==`/`hashCode`.
- **`mask_brush_test.dart`** - empty points / `radius<=0` → unchanged; hard brush
  sets target (0 erase / 255 restore); soft brush monotonic toward target
  (overlapping dabs don't fight); `_densify` midpoints; edge clamping.
- **`mask_processing_test.dart`** - `threshold`, `feather` (radius<=0 no-op,
  border-clamped), `keepLargestComponent` (4-conn BFS, all-below → empty),
  `subtract` = min(a,255-b) + size assert, **`removeObjectAt` three outcomes**
  (`miss`/`subject`/`removed`), `process` chain order.
- **`mask_tensor_test.dart`** - `packTensor` NCHW `((px/255)-mean)/std` planar +
  length assert; `unpackMask` low-range guard branch (flat→uniform by mean) vs
  min-max normalize + bilinear upscale + quantize; `ModelConfig` defaults.
- **`bundled_segmentation_engine_test.dart`** - `BundledSegmentationEngine.
  segment` with a faked `Segmenter`: decode, squash-resize to the model's
  input size (every pixel of the photo counts when it is shrunk), and
  normalized NCHW RGB bytes (8-bit, 16-bit and greyscale sources, channel
  order, a WebP's EXIF orientation); the model output maps back to a mask at
  the source resolution, which for a WebP with an EXIF orientation is the
  shown one (#125);
  every failure (decode, inference, model load, missing file) surfaces as a
  `SegmentationException` tagged `bundled`; the segmenter is created once
  across calls; `isAvailable` reflects whether the bundled asset loads.
- **`mlkit_segmentation_engine_test.dart`** - `MlKitSegmentationEngine.
  maskFromConfidence`: confidences map linearly to 8-bit alpha, out-of-range
  values clamp to 0/255, and width/height/row-major order are kept.
- **`mobile_sam_engine_test.dart`** - `MobileSamEngine` with a faked
  `OrtGraph`: the encoder gets the photo at longest side 1024 as HWC RGB
  0..255 (every pixel of the photo counts when it is shrunk; 8-bit, 16-bit and
  greyscale sources; a WebP's EXIF orientation); the decoder gets the taps
  scaled per axis with their labels and the -1 pad point, and a 256x256
  `orig_im_size`; the low-res logits map back to a source-size mask from
  the valid region only (portrait and landscape); for a WebP with an EXIF
  orientation the encoder frame, the taps and the mask are those of the shown
  photo, and an entry cached under the key from before that is not read
  (#125); one encoder pass is
  shared by `precompute` and `segmentAt` and disposed even when it
  throws; a failed pass or decoder create is retried, and one decoder
  serves every tap; embeddings are cached (two in memory, eight on disk
  with the newest and the just-saved kept, a wrong-length entry
  recomputed, a changed photo encoded again, a second engine reads the
  same sizes back); no taps answer null, an undecodable photo fails
  before the encoder is created, and `isAvailable` needs both models.
- **`mask_store_test.dart`** - `encodePng`↔`decodeAlpha` round-trip (alpha
  preserved); `SupersededMaskCollector` queue/collect (deletes only unreferenced)
  and `forget` (empties the queue, deletes nothing, also under a running collect).
  *(needs `TestWidgetsFlutterBinding` for `dart:ui`, still host-only.)*
- **`fill_source_test.dart`** - `rgbaBytes` gives the fill and mask engines
  one RGBA byte per channel: from one (grey), two (grey and alpha), three and
  four channels, against bytes worked out by formula, and for a decoded JPEG
  the same bytes as `getBytes`. `decodeFillSource` turns a WebP by each of the
  eight EXIF orientations into the size and bytes `dart:ui` decodes from the
  same file, with no orientation left on the result (#125).
  *(needs `TestWidgetsFlutterBinding` for `dart:ui`, still host-only.)*
- **`content_fill_test.dart`** - `contentFillWindow` geometry: a small
  object keeps native resolution, the window clamps to the photo, an
  oversized window downscales keeping aspect, working size never exceeds
  the window. Then `ContentFillEngine.fill`: the object is gone and
  replaced by the surrounding colour at both mask scales, the photo's
  four corners (outside the fill window) come back byte for byte, an
  empty mask and a whole-photo mask both answer null. A 16-bit RGB PNG, a
  16-bit RGBA PNG, a 1-bit grayscale PNG and a palette PNG with a `tRNS`
  chunk (#96) each decode to exactly the same fill as their 8-bit RGBA
  twin: untouched outside the window, byte for byte, and alpha kept
  everywhere. So does a WebP that is shown turned by its EXIF orientation:
  the result has the shown size and pixels (#125).
- **`patch_match_test.dart`** - the content-aware fill core
  (`contentAwareFill`): known pixels outside the hole never move; the
  fill matches the local region, not the whole photo; an empty hole is a
  no-op; an all-hole photo comes back unchanged; the same seed fills the
  same way twice; the source buffer is never mutated.
- **`fill_quality_test.dart`** - `recommendFillQuality`'s memory
  thresholds (Low memory vs Best quality, any one positive low-memory
  signal wins, no signal defaults to Best); `FillQuality.fromId`
  round-trip and unknown→null; `runFill` picks the generative tier for
  Best and falls through to content-aware on a null result, and never
  starts the generative tier for Low memory; the choice persists through
  `SettingsStore` and its provider.
- **`inpaint_available_test.dart`** - why there is no availability gate:
  a model that cannot open resolves to null instead of throwing, and
  `kInpaintModelAsset` is the path `model_conversion/convert_migan.py`
  writes.
- **`inpaint_engine_test.dart`** - `InpaintEngine` (MI-GAN) with a faked
  `OrtGraph`, as `mobile_sam_engine_test.dart` does for MobileSamEngine:
  the same 16-bit RGB/RGBA, 1-bit grayscale and tRNS-palette sources as
  `content_fill_test.dart` (#96), each pinned against its 8-bit RGBA
  twin - the recorded model input feed matches element for element, and
  the composite (unchanged outside the window, alpha kept, the fake's
  fill inside the region) matches the twin's result. The same for a WebP
  that is shown turned by its EXIF orientation, against the shown picture
  (#125).
- **`ort_session_options_test.dart`** - `ortSessionOptions()` turns
  KleidiAI off, both Gelu fusions off (semicolon-, not comma-,
  separated), and the CPU memory arena off (#66); every
  `createSession`/`createSessionFromAsset` call in `lib/` is scanned to
  pass it.
- **`test/inpaint_letterbox_test.dart`** - the MI-GAN letterbox
  geometry: `inpaintLetterbox` fits a photo into the 512 square without
  distortion (square/landscape/portrait and a fixed list of sizes);
  `inpaintWindow` crops close around the object rather than showing it
  the whole photo, staying inside the photo's bounds; `inpaintRegionBox`
  maps a mask at a different resolution into image pixels.

### 1.4 Bubble geometry - `test/editor/bubble_view_test.dart`
`kBubbleBaseSize`; `bubbleBodyRect` insets; `bubbleTailTip`↔`bubbleTailFromLocal`
inverse within clamp; `bubbleCaptionMaxLines` (lines that fit by their measured
heights, at least 1);
`bubbleFitFontSize` (fits → maxSize; oversize → shrinks toward 6.0). *(TextPainter
paths need the test binding.)* `BubbleView` at four scales: the caption's rect in
base units and its cap; a caption that fits is not capped, one too long for the
floor stays capped inside its box (#79).

Creation is separate - `test/editor/bubble_creation_test.dart`: the Bubble dock
entry opens the format picker (all five offered, each drawn by `BubblePainter`,
nothing added yet); the Add-layer menu's "Add bubble" reaches the same picker;
picking any format creates a layer with *that* shape; dismissing adds none; a
created bubble announces itself (toast + "Comic bubble" header + a pink badge on
the dock's Bubble, while Text stays honestly lit); the panel opens scrolled to
the format just picked (Whisper is past the fold); the panel's format row still
reshapes in place; and `bubbleShapeTileHeight` keeps a tile inside its measured
box at text scales 1.0-2.0, with and without the description. *(That last group
pumps the tile alone: `EditorScreen` has its own pre-existing large-font
overflows - top bar, outer column - which would mask it.)*

### 1.5 Editor controller - `test/editor/editor_controller_test.dart`
Via `ProviderContainer` + `loadProject(Project.empty(...))`, fake asset paths:
- Add: `addTextLayer`/`addBubbleLayer`(name rule)/`addEmoji`/`addImageLayer`
  (auto-name "Photo","Photo 2", cascade offset) - all select the new layer.
- Layer ops: `removeLayer` (deselect), `duplicateLayer` (nudge+select, missing→no-op),
  `reorderLayer` (clamp), `toggleVisibility`, `setOpacity`, `updateTransform`,
  `renameLayer`.
- Image ops: `updateImageAdjustments`, `updateImageOutline`, `setImageMask`
  (null→clearMask), `setImageCrop`, `replaceImageAsset` (keeps transform/mask/
  crop/adjustments); other layer types untouched.
- Text/bubble: `updateTextLayer` mirrors name=text; `updateBubbleLayer` never
  renames to blank; per-group coalesce.
- Tool/selection: `setTool` clears coalesce; `selectLayer(null)`.
- **Undo/redo**: `canUndo`/`canRedo`; coalesce folds same-key edits into one step;
  `endEdit` resets key; `_maxHistory=50` cap (push 51, oldest dropped); undo/redo
  clear selection; redo cleared by new commit.
- `loadProject` resets stacks + `_bumpSeqPast` (new ids beyond loaded max);
  `EditorState.loadId` changes on every load, also of an equal project, and on
  nothing else (edit, undo, redo, `setTool`, `selectLayer`, `selectFrame`).
- Canvas: `setCanvasSize` (no-op unchanged; scaleContent scales pos/scale; clamp),
  `cropCanvas` centered, `cropCanvasRect` shift + no-op identical.
  On a collage all three also carry the photos to their new cells (#130), which
  is `test/grid/canvas_change_test.dart`: every photo covers its cell in every
  layout and every frame, hidden or not, and the grid stays as it was; a panned
  and zoomed photo, a caption and a bubble keep their place in the cell; a layer
  in no cell, or in one the grid does not have, moves as in an ordinary project,
  and so does a photo whose cell has no room on a small canvas; one Undo gives
  the collage back; and an export after Canvas size shows no border colour.
- Frames (dead UI but live logic): `addFrame`/`deleteFrame`(≥1)/`duplicateFrame`/
  `reorderFrame`/`selectFrame` bounds.
- `isMaskReferenced` (live project OR any undo/redo snapshot).
- **`late_result_test.dart`** - the real `EditorScreen` with its slow steps held
  (mask save, engines, image import, resampler): an erase stroke, a cut-out from
  the panel and from the dismissed sheet, Remove object erasing and filling,
  Flatten, Resize image, and a photo from the gallery, the clipboard and into a
  grid cell. Each lands when nothing else was opened. Each is dropped without a
  toast when another project with the same layer ids was loaded meanwhile: that
  project is unchanged and not saved, and the old one keeps its mask file. Failed
  work says nothing there either; work asked for after a load lands; a dropped
  stroke does not come back when its project is opened again; a layer deleted
  under its cut-out gives one toast (#103). The AI Cut sheet left open over a
  failed save or engine says so and offers the cut-out again, or stays on done
  after a feather change; over a deleted layer it closes (#106).
  Of the cut-outs and feather changes asked for on one photo the newest stays,
  whichever is ready last, and a mask that was replaced is deleted once undo
  cannot reach it (#108). While a cut-out or a feather change of a closed AI
  Cut sheet runs, the canvas is covered and the panel's button is busy, so a
  stroke tried then does nothing. Resize image waits for every cut-out in
  flight, and none starts while a photo is resized or an object is removed or
  filled (#111), or while layers are merged (#115).
  Work is dropped in its own project too once the layer it read has changed: by
  an undo, by its photo being deleted, and for Flatten by a photo that is hidden
  or moved in the stack, or by another layout that changes the cell and not the
  photos (#133). The project stays as the user left it, Redo included,
  and only a cut-out and a merge say so. Undo and Redo are off while a photo is
  resized, an object is looked for or filled, layers are merged or a background
  is removed. Behind a stroke that is still being written they wait: Undo takes
  back that stroke only and Redo brings it back, and neither reaches a project
  opened meanwhile. Flatten does not start during a fill or a cut-out, and a
  second tap on it says nothing (#115).
- **`image_import_test.dart`** - `ImageImportService` with a fake system picker:
  while it is open, for one photo or for several, another pick does not ask for
  it and comes back empty; after a pick that threw, the next one asks again and
  its error comes through (#116).
  `recoverLostPick` (#123): the files are stored in the order of the answer, and
  no more than the limit are copied; an empty answer, a missing plugin and one
  that does not have the call mean that nothing was lost; an error that the
  plugin kept comes through although it has an empty list next to it, and so
  does one of the call itself; a photo can be picked while the question waits.

### 1.6 Persistence - `test/persistence/`
- **`project_repository_test.dart`** - `ProjectRepository(baseDir: tmp)`:
  save↔load round-trip, atomic `.json.tmp`, `list()` recency sort, corrupt
  manifest → `.json.corrupt` quarantine (skipped), `load(missing)`→null,
  `duplicate` (fresh ids, `<name> copy`, shared asset paths), `delete`,
  `sweepOrphanAssets(Duration.zero)` (deletes only unreferenced `img_*`/`mask_*`;
  aborts if any manifest unparseable / `.corrupt` present; young files kept).
  While a write of the same project is in flight (#98): a second save waits and
  wins, `load` returns what is being written, `delete` leaves nothing behind, and
  a save that fails tells its caller without failing the one behind it.
  After a write that failed (#114, `test/support/test_disk.dart`): a newer save
  still being written when the next try is due is the only one that lands, and
  a `load` asked meanwhile waits for it; `delete` during a save that then fails
  leaves nothing, also with an older try due meanwhile; the sweep keeps the
  photo and mask of the project that waits until it is deleted; a `duplicate`
  that failed does not appear later, and one of a waiting project has its
  unsaved edits; `list` has them also when the try lands while it reads.
- **`new_project_persists_test.dart`** - the Home start flows that fill a project
  before the editor mounts, with a stub import and a recording repository. "Open
  a photo" saves before the editor is there; a cancelled pick saves nothing,
  opens no editor and says nothing. A pick that throws is reported and opens no
  editor; a first save that throws is reported and the editor opens all the
  same. A new Photo Grid: a pick that throws is reported and opens the empty
  collage, a cancelled one opens it without a message, and a failed first save is
  reported with the editor open (#116).
  Photos lost before the start (#123): one opens like "Open a photo", two and
  three as a collage with every cell filled, and a failed first save is reported
  with the editor open. An error is reported once, on Home. After photos or an
  error nothing is asked any more, also not when the app comes to the front. With
  nothing lost, Home asks once more after 2 s and says nothing. A photo that only
  the second question finds opens, also when the app had started behind the
  picker and came to the front later.
- **`load_is_not_an_edit_test.dart`** - the real `EditorScreen` with a recording
  repository, already mounted when a project is loaded: loading another project
  saves nothing and the next edit is saved; the same for a project equal to the
  open one.
- **`reopen_project_test.dart`** - leaving the editor and opening a project again
  right away (#98), through the real router and a real repository on a temp dir.
  Menu, All projects, the open project's tile: the session is there, one more
  edit is saved on top of it, no editor stays mounted under the list, and one
  Back is Home, also after a second round; an edit made right before the menu
  opened is there. Back, then the Home tile 60 to 450 ms later: the same, also
  with an edit still unsaved at Back. While the file is read, a second tap opens
  no second editor and Back cancels the opening; a missing or cut-off file opens
  the listed copy. With a write held: a new project appears on Home once it
  lands, an edit made during it is not lost at Back and is saved after the next
  pause when the user stays in the editor (#107), and a drag starts no second
  write before it pauses.
  After an autosave failed on a full disk (#114): Delete on Home, and the
  project does not come back once there is room, whether the write failed before
  Back or after it; opened again, it shows the unsaved edit and the next one is
  saved on top; Home lists the edit, also of a new project without a file, while
  the disk is still full, and it is saved later; Rename on Home keeps the new
  name and the edit, with room before or only after it; more edits in the open
  editor give one message and one write, with the newest.
  What Home saves itself on a full disk (#116): a Rename, on Home or in All
  projects, says so only when it failed and lists the new name at once, also on
  Home when All projects was left before the write failed. "Open a photo" opens
  the editor, and the project is saved later without an edit, also after Back to
  Home, which lists it meanwhile.
  Duplicate, from the tile's menu on Home and in All projects (#119): it lists
  the copy and says nothing, on Home in Polish with the Polish word in its name;
  on a full disk it says so and no copy appears later; for a file cut off after
  it was listed it says so and the tile goes. All projects left before the work
  is done: Home gets the copy when it could be written and none when the disk is
  full, and no tile stays of a project whose Delete was still running.
  Photos picked on Home, with a pick that the test holds open (#122), for "Open a
  photo" and for Photo Grid: Home is covered, so a tap on a tile, a start card or
  the menu button and a swipe from the left edge do nothing; it can be used again
  after a pick that was cancelled or failed; it stays covered while the first
  save is held, and then the editor opens with the last photo selected and the
  photos measured; the photos are saved also when Home is gone by then. A second
  tap before the cover is up asks for photos once; a screen reader finds the
  cover and nothing under it; the cover keeps Home's `Scaffold`, and its label is
  not underlined. With another project opened meanwhile (a collage with photos in
  the same cells, or none; before the pick ends, during the first save, or still
  being read when the import starts): its file and the open document are as they
  were, one editor is mounted, one Back is Home, and the new project is on disk
  and listed. A pick that was cancelled or failed then opens and saves nothing.
  Photos lost before the start, with an answer that the test holds back (#123).
  Home is never covered for them. On an idle Home the editor opens with the photo
  selected and the canvas in its size, also with the side menu open. The photo is
  only saved and listed when a project was opened from its tile (it stays as it
  was), also after Back and between two questions; when Settings was opened,
  before the answer or during the first save; when the "New project" sheet is
  open; and while "Open a photo" or Photo Grid waits for its pick, which then
  opens. It is saved also when Home is gone.
- **`test/home/drawer_new_project_test.dart`** - the side menu's "New project"
  through the real router and a recording repository. From Home it opens the
  editor on a new project and saves nothing. From the editor it replaces that
  editor (one Back is Home) and the new project's first edit is saved once; the
  previous project's last edit, unsaved because the disk is full, reaches the
  disk later beside an unsaved edit of the new project (a real repository,
  #114), and a mask file it shares between two layers stays on disk after an
  erase stroke on one of them (a real stroke on real PNGs).
- **`test/home/photo_project_test.dart`** - the projects Home makes of imported
  photos (#122). One photo: the canvas has its size and it fills the canvas; of
  unknown size, 1080 x 1080 and unscaled. A collage: names, paths, cells and
  transforms as `addPhotoToCell` gives them, also with a photo of unknown size;
  photos beyond the last cell are left out. The localized label is numbered from
  the second photo, and no layer id meets one that the editor adds later.
- **`settings_store_test.dart`** - `SettingsStore(baseDir: tmp)`: onboardingSeen
  default false→persist true; segmentationModelId null→persist; proEntitled;
  corrupt `settings.json` → treated as `{}` (never throws).
- **`grid_style_autosave_test.dart`** - the real `EditorScreen` with a
  recording repository, on a two-cell collage without photos: border width,
  corner radius, border color, photo count and undo/redo of a grid change
  are each autosaved; switching frames saves nothing.

### 1.7 Config / registry / entitlement - `test/config/`
- **`ads_config_test.dart`** - `useTestAds==true` → banner/interstitial/rewarded
  return the Google test ids.
- **`bundled_licenses_test.dart`** - `registerBundledLicenses(fakeBundle)`
  yields one `LicenseEntryWithLineBreaks` per entry, covering every
  bundled font plus the three models (MobileSAM and U²-Netp share one
  Apache-2.0 notice, MI-GAN carries its own MIT one). The reverse
  direction too: every model and font `pubspec.yaml` bundles has an
  entry in `bundledLicenses`, and every asset an entry points at is
  actually bundled - the gap that let MI-GAN ship a release
  unregistered. (The "no GPL/CC-BY-NC" check is `test/smoke_test.dart`'s,
  not this file's.)
- **`seg_model_test.dart`** - `SegModel.fromId`/`fromEngineId` mappings + unknown
  fallbacks; enum data.
- **`segmentation_registry_test.dart`** - fake engines: `resolve` prioritizes
  `preferredId`, returns first available; `segment` falls through on
  `SegmentationException`, null when none available.
- **`ai_capability_test.dart`** - fake `platformServicesProvider.memoryInfo`:
  null→allowed; lowRam→denied; <3 GiB→denied (GiB reason); else allowed.
- **`entitlement_test.dart`** - `EntitlementController.grant()` idempotent +
  persists (fake settings store); `IapService.loadProduct` null on empty list
  (fake `InAppPurchase`).

### 1.9 Export output - `test/export/export_output_test.dart`
The artefact the user keeps, decoded by an **independent** decoder
(`package:image`, not the engine that produced the bytes): PNG signature +
alpha kept + the corner transparent + the content opaque and the right colour;
"not blank" (>5% of pixels painted); JPEG SOI marker + transparency flattened
onto **white**, not black; WebP RIFF/WEBP container; `outputWidth` honoured with
height from the canvas aspect; half-res is half in both axes AND the composition
scales with it (not just the frame); a grid export fills its margin with the
border colour at the chosen width; and PNG vs WebP agree on a semi-transparent
layer - the straight-vs-premultiplied alpha trap `_rasterize` warns about; and a
real photo's WebP export is smaller than its PNG and decodes to the same pixels,
full-bleed and as a 60%-scaled cut-out on a transparent background.
*Mutation-checked: flattening JPG onto black and dropping the output scale each
fail exactly one of these.*

`test/export/export_format_test.dart` taps Save on the real `ExportScreen` and
then another format chip while the picture renders: the file name, the MIME type
and the first bytes are all of the format chosen at Save, for PNG, JPG and WebP.
Share takes the three from the same `_render()` and has no test of its own.

### 1.10 Visual regression - `test/rendering/project_render_golden_test.dart`
Four goldens driven through `ProjectRenderer` itself, so a golden **is** an
export: all five bubble formats; compositing (shadow / rotation / opacity /
a multiply blend **over a backdrop**, without which the blend is
indistinguishable from normal); a photo grid proving border-as-fill, per-cell
clipping and the free layer on top; and captions, which pin the #79 auto-fit's
size and line count. Photo layers are avoided on purpose - an `ImageLayer` would
make the golden depend on a fixture file and an async decode.

`test/flutter_test_config.dart` swaps in a comparator with a **0.5%** pixel
tolerance, because a developer's Windows machine and CI's Linux differ by a few
anti-aliased pixels along curves and byte-exact goldens would teach everyone to
ignore failures. It is tight enough to bite: a 0.72→0.80 change to the shout
star's spike ratio produces a 3.72% diff. Regenerate with
`flutter test --update-goldens test/rendering` and **look at the PNGs** before
committing.

The file is `@Tags(['golden'])`, so CI's `flutter test --exclude-tags golden`
skips it - the policy `dart_test.yaml` has always documented. (ci.yml ran a bare
`flutter test` until the first golden was written, at which point the two would
have disagreed in the worst way.)

### 1.11 Accessibility - `test/a11y_test.dart`
`labeledTapTargetGuideline` over the editor (with layers + a selection, on the
Layers panel, and on the bubble panel), Home and All projects - pumped at
412x915 **with real insets**, because a zero-inset surface makes the guideline
skip edge-flush nodes and pass vacuously. Plus direct size assertions on the two
controls the audit named: the canvas delete handle (>=48dp) and each colour
swatch (>=40dp).

`androidTapTargetGuideline` is deliberately NOT applied wholesale - it also
fails the Export pill (37dp) and the editable project title (21dp), which are
the approved design.

### 1.12 Photo crop - `test/editor/crop_button_test.dart`, `test/rendering/image_decode_test.dart`
The Adjust panel's Crop button, driven through the real `EditorScreen` over a
real PNG on disk: the overlay opens for both decode branches (<=1080 wide and
downscaled), the px readout is in **source** pixels though the preview is
capped, a corner drag reaches the model, a body drag moves without resizing,
"Edit crop" reopens on the existing crop, cancel leaves it alone, an unreadable
file toasts instead of crashing, and the cropped two-button Row lays out in
portrait, in landscape and at a 1.8x text scale.

This is the coverage whose absence let the button ship **dead**: it decoded with
`ImageDescriptor.dispose()` ahead of `Codec.getNextFrame()`, which fails every
time, and `editor_crop.feature` asserted the crop state by calling
`setImageCrop` on the controller - so nothing had ever pressed the button.
`image_decode_test.dart` pins the dispose order in `decodeImageFile`, now the
app's single photo decoder, plus the width/height caps and the no-upscale rule.

Two of these tests exist because a widget test could reach what a device test
had not: the corner handles lost the gesture arena to the crop body, and a
source under 16px inverted a `clamp` range. Both were real, neither was the
reported crash.

In a collage of two landscape photos side by side, one is cropped to its top
half: it still covers its cell, and Reset crop gives back its old scale and
place (#136).

### 1.13 Layer scale + rotation - `test/editor/layer_transform_sliders_test.dart`
The Adjust panel's Scale and Rotation sliders, driven through the real
`EditorScreen`: a text or bubble layer gets them (Adjust used to answer anything
but an `ImageLayer` with an empty hint), a photo keeps them alongside its own
crop and colour controls, and nothing selected is still the empty state.

The rest is what the sliders are FOR. A caption at 6% is a couple of pixels
across, which is smaller than any finger can pinch - the hit box IS the layer -
so the test drives it back from there and pins both ends of the range against
the pinch gesture's own clamp (0.2-6.0), which is the number the two paths have
to share. Rotation is swept a pixel at a time across the middle of its track:
the model must come to rest either exactly level or a visible angle away, never
at the 0.4° that reads as a mistake. A layer already past a full turn (the
canvas accumulates rotation across pinches) shows its wrapped angle without the
panel rewriting the layer, and one drag stays one undo step.

A photo that fills a **grid cell** has neither slider, and that is the
assertion: `EditorCanvas._clampToCell` keeps a cell photo covering its cell, so
an unclamped slider would be a second path to the hole in the collage that clamp
exists to prevent. A caption in a cell still gets them - captions are never
clamped there.

### 1.14 Swap by drag - `test/grid/drag_swap_test.dart`
One finger drags a collage photo onto another cell, on the real `EditorCanvas`
(#131). The cell under the **finger** takes it, whatever the layout and the
photo's shape: the default layouts of 2 to 5 photos with portrait, square and
landscape photos, a short drag across a border, a drag whose photo centre would
be over a third cell, and an empty cell. Every photo still covers its cell.

Nothing is swapped when the finger stays in the cell (a wide photo can be panned
all the way to its edge), comes back before it lifts, lifts on the border or
outside the canvas, or began in an empty cell; nor by a pinch, by a second
finger that lands during the drag, or when the system takes the touch away.

One Undo takes the drag back, with and without a pan before the swap, and the
next edit of the photo is a step of its own. The cell that would take the photo
is outlined, in the shape it is clipped to, only while the finger is over it.

The canvas is 1080 wide and shown at 400, so a point left in screen pixels lands
in the wrong cell; `cell_viewport_test.dart` shows 400 at 400 and cannot see
that. The photos are real files, and each test first waits for the selection
frame to take their shape: until then every photo counts as square.

### 1.15 A photo and its cell - `test/grid/cell_fit_test.dart`, `test/grid/merge_in_cell_test.dart`
A collage photo keeps its zoom and its part of the picture through every change
of the cells, and always covers its cell (#133). Each change is made through the
real controller, for every layout with photos of 3:4, 4:3, 1:1 and 16:9, and then
taken back: another layout (all 256 pairs, also with cropped photos and with
photos turned by 10 and 90 degrees), another photo count, a divider, Shuffle all
the way round, a photo dragged to the last cell, Canvas size, a crop, and the
border width. "Covers" means that the cell's four corners lie in the photo, and
"back" is the old scale and place.

A photo that was panned comes back too if the other cell had room for its place;
the test beside it has the numbers for one that had not. A border slider dragged
to its end and back is one undo step that moves nothing. Cells without an area
(wide borders on a small canvas) take no photo's scale to 0, and are covered as
soon as they have one again. A new border color changes no layer.

A new crop changes the photo's shape and not the cell (#136). Every collage
photo, as placed and turned by 10 and by 90 degrees, is cropped five ways with
`setImageCrop` (to the left, right or top half, and a tenth off the top or the
right), covers its cell from the middle, and comes back with the full rect. A
panned photo keeps its offset from the middle of the cell, times the factor of
its zoom, and is moved where that would not cover. A photo in no cell, of an
unknown size or in a cell without an area is only cropped. A crop and its reset
are two undo steps, and the crop a photo has already is none. A photo that was
left with a bare strip covers its cell after the next crop or Reset crop.

On the real `EditorCanvas`: the shape comes from the photo's file, a file that
could not be read is tried again when the project is opened again, and a photo
turned by two fingers is zoomed in just as far as its corners need.

Layers merged inside a cell become a picture of that cell, out to whole pixels.
The export is the same before and after the merge, within 2 per channel, and
after another layout no border color shows inside a cell. A cell that begins
inside a pixel is one of the two cases.

### 1.8 Extend existing
- **`mask_mapper_test.dart`** (extend): rotation≠0 (un-rotate), layerScale≠1,
  non-square imageSize, top/bottom crops (dy), `boxSize` override, and
  **`radiusToMask`** (currently untested).
- **`smoke_test.dart`** (extend/`about_data_test.dart`): assert remaining
  `AboutInfo` fields, each `privacyHighlights` bullet, and per-category
  `licenseNotices` rows.

---

## Tier 2 - On-device BDD integration (`integration_test/bdd/`)

Gherkin `.feature` + `bdd_widget_test`-generated tests, run via `./e2e.ps1`.
**Written now, launched on device later.** Shared infra to add first:

- **`test/step/_e2e_support.dart`** (extend): add `preSeedPro()` - write
  `{"proEntitled":true,"onboardingSeen":true}` to
  `getApplicationDocumentsDirectory()/settings.json` **before** `app.main()`
  (opens the AI gate + skips onboarding); add `seedPhoto(tester)` -
  `storeBytes(rootBundle 'assets/branding/logo.png')` → `addImageLayer(assetPath:)`
  → `settle`.
- New "Given" steps: `the app is launched as Pro with a photo project`,
  `a photo layer is added`, etc.

### Feature files & scenarios
- **`app_launch.feature`** *(exists)* - cold start → Home.
- **`onboarding.feature`** - first-run shows page 1; Next advances to page 2/3;
  Get started → Home; Skip from page 1 → Home; (fresh settings each: needs a step
  that clears the seen-flag).
- **`home.feature`** - Home shows New project + empty Recent ("No projects yet");
  hamburger opens drawer; drawer "All projects" → All Projects screen; "About" →
  About sheet; drawer "New project" → size sheet → editor.
- **`canvas_size.feature`** - size sheet presets set W×H; invalid (0 / <16 / >8192)
  disables Create; custom valid enables it; editor "Canvas size" resize + "Scale
  layers to fit".
- **`editor_layers.feature`** - Add text adds a `TextLayer`; Add bubble adds a
  `BubbleLayer`; Layers panel lists them; duplicate adds a copy; visibility toggle;
  delete removes; undo restores a deleted layer; redo re-deletes; delete-handle
  removes selected.
- **`editor_text.feature`** - add text, type a caption (assert `TextLayer.text`),
  pick a font (assert `fontFamily`), change size/color via provider state.
- **`export.feature`** - the save scenarios now assert **the image was saved to
  the device** (the `Saved · <location>` confirmation), not merely that nothing
  threw. `ExportScreen._save` catches everything and answers with a snack, so the
  old "no unhandled error occurred" passed on a device where saving never worked.
- **`editor_bubble.feature`** - the Bubble tool opens the format picker; each of
  the five formats can be created from it (outline over `BubbleShape.values`);
  dismissing it adds nothing; then change format (Speech→Thought), type text,
  set fill/outline colors - assert `BubbleLayer` state.
- **`editor_photo_adjust.feature`** *(seeded photo, Pro)* - brightness/contrast/
  saturation/hue/opacity/outline sliders update `ImageLayer.adjustments`/opacity/
  outlineWidth; Reset restores identity.
- **`editor_crop.feature`** *(seeded photo)* - `setImageCrop` state path: crop →
  `isCropped` true, "Edit crop"/"Reset crop" appear; Reset crop → full rect.
  Note it calls the controller directly and so does **not** cover the button or
  the crop overlay - §1.12 does that, and had to be written because this one
  passed while the button was dead.
- **`editor_erase.feature`** *(seeded photo)* - Erase tool → canvas drag → a
  `maskPath` is set (pure-Dart brush, no gate); Restore mode.
- **`editor_ai_cut.feature`** *(seeded photo, Pro)* - AI Cut sheet → Remove
  background → a mask is applied (real on-device ML). *(Device-hardware dependent.)*
- **`editor_object_removal.feature`** *(seeded photo, Pro)* - object-removal tap
  paths + subject-guard toast + capability fallback. *(Hardware dependent.)*
- **`export.feature`** *(seeded photo, Pro)* - Export screen: format PNG/JPG/WebP,
  resolution chips update the output summary; Save renders bytes (assert no
  exception / a saved-location or a produced file).
- **`go_pro.feature`** - not-Pro shows Go Pro + Restore; drawer/About upsell
  visible; (Pro-seeded) upsell hidden, "You're Pro" shown.
- **`about.feature`** - drawer → Privacy screen (policy link, on-device banner);
  drawer → Licenses screen (category cards, "View full license texts").
- **`photo_grid.feature`** - a seeded collage opens on the Grid tool; layout /
  photo count / border sliders drive it; a collage exports. The collage is
  seeded through the controller because the create flow ends in the system
  photo picker (Tier 3).
- **`editor_effects.feature`** *(seeded photo)* - the Effects panel offers
  filter / HDR / vignette / shadow / blend; a filter applies, fades by
  strength, and can be taken back off; HDR + vignette; a shadow with
  direction/distance/blur/density; a contour; blend mode; Reset clears the lot;
  and a caption gets a shadow + outline of its own.
- **`editor_merge.feature`** - Merge down and Flatten are hidden with a single
  layer, fold a stack into one photo layer, and undo in a single step.
- **`tablet_layout.feature`** - resizes the VIEW either side of the 600-px
  breakpoint and asserts both branches on real hardware: a tablet in portrait
  gives the editor canvas the width while a phone keeps the 460 cap, Home pairs
  its start cards only on a tablet, and the tool panel still hugs its content.
  Runs on whatever device is attached, since it sets the size itself.
- **`editor_landscape.feature`** - rotating turns the dock into a vertical rail,
  the tool panel folds away and comes back, tools still work, and rotating back
  restores the horizontal bar. The rotation resizes the test surface rather than
  driving the real sensor - see the note in the feature.

**Run the suite in both orientations.** The device's own rotation decides how
the app lays out, so `adb shell settings put system user_rotation 1` and a
second pass is a genuinely different run - it is what found the overflowing
sheets, the drawer's lost footer, and three step definitions that only worked
because nothing had ever been below the fold.

### Standalone device tests (`integration_test/`, outside `bdd/`)

Six top-level files beside `integration_test/bdd/`. None of them is a
Gherkin feature, and `./e2e.ps1` does not run any of them - each runs on
its own, `flutter test integration_test/<file> -d <deviceId>`, as its own
file header says.

- **`app_smoke_test.dart`** - boots the real app to Home, creates a blank
  project and reaches the live editor, and adds a comic bubble through
  the real format picker and painter - the device-only init (plugins,
  ONNX, fonts, theme, routing) a widget test cannot reach.
- **`bdd_suite_test.dart`** - every BDD feature in `integration_test/bdd/`
  except `editor_ai` (hardware/ML-dependent, run on its own) runs as a
  `group()` in one binary, so a device build happens once instead of once
  per feature. `test/bdd_suite_coverage_test.dart` fails in CI when a
  feature is added to the folder but not to the suite.
- **`content_fill_device_test.dart`** - content-aware fill on a real
  device: fills a small object at native resolution and a large one on
  the downscale path, reports where the time goes
  (decode/fill/encode), and the cut-out panel's Fill/Erase chooser
  builds on the device with Fill as the default, showing the Best
  quality or the Low memory explainer, whichever this phone picks.
- **`device_fonts_device_test.dart`** - the phone's own fonts: every
  bundled caption font draws in its own face (not the fallback), the
  scan finds the device's Latin fonts (Roboto always present,
  OFL/Apache-licensed, within the size cap), a registered device font
  changes how text lays out, and an export waits for a font it has not
  loaded yet.
- **`inpaint_device_test.dart`** - the MI-GAN tier: the bundled asset is
  really there, a fill on-device runs and removes the object (catching
  the corrupted-output failure mode reported against MI-GAN upstream in
  issues #15/#24), and repeated fills do not keep their working memory
  now that the ORT CPU arena is off (#66).
- **`ort_engines_device_test.dart`** - MobileSAM and U²-Net on real
  hardware with the app's own session options (#64): the SAM
  encoder+decoder find the tapped object, and U²-Net lifts the subject
  off the background. Run it on an ARM phone, not only the x86
  emulator, where ORT takes another path through the fp16 models (1.4.2
  passed it there while MobileSAM would not create a session on a
  Xiaomi 15 Ultra). It is also the first thing to run on a Snapdragon
  8 Gen 5 / 8 Elite Gen 5 phone (SME without SME2, the hardware #64
  crashed on), where a failure kills the process instead of failing a
  test.

---

## Tier 3 - Manual-only (documented, not automated)

- **System photo picker & camera** (`_pickPhoto` → image_picker) - real OS UI.
  This covers the Photo Grid create flow end to end (New project → Photo grid →
  count/layout/size → multi-pick fills the cells) and the tap-an-empty-cell
  import, both of which end in the picker.
- **A photo taken or picked while Android ends the app** (#123) - the widget
  tests have no plugin, and so not the moment at which it stores the photo. In a
  project, Add → Take photo; with the camera open,
  `adb shell am kill tech.idct.chromis`; `adb shell pidof tech.idct.chromis` has
  to print nothing; then confirm the photo. The app starts, and the photo opens
  in a new project. The photo picker leaves the app visible, and `am kill` spares
  it then: with photos selected for a Photo Grid go to the launcher, kill the
  app, return through Recents and tap Done. All photos are in the collage, in any
  order.
  After a failure the path is still in the app's
  `shared_prefs/flutter_image_picker_shared_preference.xml`.
- **Clipboard paste** (`_pastePhoto` → Pasteboard) - needs real clipboard image.
- **Effects on real photographs** - the automated coverage proves the controls
  drive the model and that preview and export agree; whether a look is *good*
  is a human call. `./tool/seed_device_photos.ps1` puts a spread of landscapes,
  animals and a low-light portrait in the device gallery for exactly that.
- **Fill quality on real photographs** - `content_fill_test.dart` proves the
  object is gone and the rest of the photo is untouched; whether the rebuilt
  background *reads* as background is a human call, and it is the thing that
  varies most by subject. `./tool/seed_device_photos.ps1` seeds the spread.
- **Generative Fill / MI-GAN tier** - the model is bundled.
  `integration_test/inpaint_device_test.dart` (Tier 2's standalone device
  tests, above) proves three things on a device: the asset ships, a fill
  runs and removes the object, and repeated fills do not keep their
  working memory (the ORT arena is off). Run it after any ORT or model
  change. Whether its fill looks right on real photographs is the
  manual part.
- **MobileSAM object removal on <3 GiB devices** - capability-denied by hardware.
- **Frames / animation UI** - exists in code but is **UI-unreachable** (no dock
  entry / no `setTool(frames)`); do not write E2E until product exposes it.
- **Real AdMob fill & UMP consent form** - test units + best-effort consent; the
  rewarded gate fail-opens in tests (so we pre-seed Pro instead).

---

## Execution

```bash
flutter test test/            # Tier 1 - host, no device, must be green
./e2e.ps1                      # Tier 2 - on the connected device (later)
```

CI note: Tier 1 is the CI gate (fast, deterministic, no device). Tier 2 is a
device/emulator job. Regenerate BDD tests after editing features:
`dart run build_runner build`.
