import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/rendering/canvas_geometry.dart';

/// Imports photos into the app: picks from the gallery or camera (downscaled to
/// keep memory in check) and copies the result into the app's project assets so
/// the [ImageLayer.assetPath] stays valid across launches.
class ImageImportService {
  ImageImportService({ImagePicker? picker}) : _picker = picker ?? ImagePicker();

  final ImagePicker _picker;

  /// Set while the system picker is open.
  bool _picking = false;

  static const double _maxDimension = kMaxPhotoSide + 0.0;
  static const int _quality = 92;

  /// Returns the stored asset path, or null if the user cancelled or a picker
  /// is open already.
  Future<String?> pickFromGallery() => _pickAndStore(ImageSource.gallery);

  Future<String?> pickFromCamera() => _pickAndStore(ImageSource.camera);

  /// Picks up to [limit] photos in one go and stores them, returning their
  /// asset paths in pick order. Used to fill a whole Photo Grid from a single
  /// trip to the gallery; returns an empty list if the user cancels or a picker
  /// is open already.
  Future<List<String>> pickMultipleFromGallery({int? limit}) async {
    final picked = await _onePick(
      () => _picker.pickMultiImage(
        maxWidth: _maxDimension,
        maxHeight: _maxDimension,
        imageQuality: _quality,
        limit: limit,
        requestFullMetadata: false,
      ),
    );
    final stored = <String>[];
    for (final file in picked ?? const <XFile>[]) {
      stored.add(await storeXFile(file));
    }
    return stored;
  }

  /// Asks for the photos of a pick whose answer had nowhere to go: Android ended
  /// the app while the gallery or the camera was open, and started it again with
  /// the result. Stores the first [limit] of them, all without one, and returns
  /// their asset paths. Empty when nothing was lost, as on almost every start.
  ///
  /// The plugin keeps them in a set, so their order says nothing about the pick.
  /// Not a pick itself: the picker can be opened while this waits (#123).
  Future<List<String>> recoverLostPick({int? limit}) async {
    final LostDataResponse lost;
    try {
      lost = await _picker.retrieveLostData();
    } on MissingPluginException {
      return const [];
    } on UnimplementedError {
      // Only Android ends an app under its own picker.
      return const [];
    }
    // Before the files: next to an exception they are an empty list, not null.
    if (lost.exception case final exception?) throw exception;
    final files = lost.files ?? const <XFile>[];
    final stored = <String>[];
    for (final file in files.take(limit ?? files.length)) {
      stored.add(await storeXFile(file));
    }
    return stored;
  }

  Future<String?> _pickAndStore(ImageSource source) async {
    final picked = await _onePick(
      () => _picker.pickImage(
        source: source,
        maxWidth: _maxDimension,
        maxHeight: _maxDimension,
        imageQuality: _quality,
        requestFullMetadata: false,
      ),
    );
    if (picked == null) return null;
    return storeXFile(picked);
  }

  /// Runs [pick] unless the system picker is open already, and answers null
  /// then. `image_picker` has one pending slot for every kind of pick: a second
  /// call fails with `already_active`, although the first one is fine (#116).
  Future<T?> _onePick<T>(Future<T> Function() pick) async {
    if (_picking) return null;
    _picking = true;
    try {
      return await pick();
    } finally {
      _picking = false;
    }
  }

  /// Pastes an image from the system clipboard, if any. Returns the stored asset
  /// path, or null when the clipboard holds no image.
  Future<String?> pasteFromClipboard() async {
    final bytes = await Pasteboard.image;
    if (bytes == null) return null;
    return storeBytes(bytes);
  }

  /// Copies [file] into the project assets directory and returns the new path.
  /// Exposed for testing with a synthetic [XFile].
  Future<String> storeXFile(XFile file) async {
    final assets = await _assetsDir();
    final ext = file.name.contains('.') ? file.name.split('.').last : 'png';
    final dest = '${assets.path}/img_${_stamp()}.$ext';
    await File(file.path).copy(dest);
    return dest;
  }

  /// Writes raw image [bytes] into the project assets directory.
  Future<String> storeBytes(Uint8List bytes, {String ext = 'png'}) async {
    final assets = await _assetsDir();
    final dest = '${assets.path}/img_${_stamp()}.$ext';
    await File(dest).writeAsBytes(bytes);
    return dest;
  }

  /// Copies an image at [path] (e.g. a file shared from another app) into the
  /// project assets directory.
  Future<String> storeFilePath(String path) async {
    final assets = await _assetsDir();
    final ext = path.contains('.') ? path.split('.').last : 'png';
    final dest = '${assets.path}/img_${_stamp()}.$ext';
    await File(path).copy(dest);
    return dest;
  }

  Future<Directory> _assetsDir() async {
    final base = await getApplicationDocumentsDirectory();
    final assets = Directory('${base.path}/projects/assets');
    if (!assets.existsSync()) await assets.create(recursive: true);
    return assets;
  }

  int _stamp() => DateTime.now().microsecondsSinceEpoch;
}

final imageImportServiceProvider = Provider<ImageImportService>(
  (ref) => ImageImportService(),
);

/// Decodes just enough of the image at [path] to read its pixel size (used to
/// size a canvas to a photo, or to scale-to-fit a photo into a fixed canvas).
Future<ui.Size?> decodeImageSize(String path) async {
  try {
    final bytes = await File(path).readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final size = ui.Size(
      frame.image.width.toDouble(),
      frame.image.height.toDouble(),
    );
    frame.image.dispose();
    codec.dispose();
    return size;
  } catch (_) {
    return null;
  }
}
