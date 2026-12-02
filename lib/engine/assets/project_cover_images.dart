import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../backends/artemis/pfs_bridge.dart';
import '../backends/artemis/project_charset.dart';
import '../backends/artemis/project_vfs.dart';
import '../shared/native_library.dart';
import '../backends/renpy/renpy_installation.dart';
import '../../models/game_engine.dart';

part 'project_cover_archives.dart';
part 'project_cover_native.dart';

const _maxImageBytes = 32 * 1024 * 1024;
const _imageExtensions = {'.png', '.jpg', '.jpeg', '.bmp', '.webp', '.gif'};

String _basename(String path) => path.replaceAll('\\', '/').split('/').last;

bool _isImage(String name) => _imageExtensions.any(name.toLowerCase().endsWith);

_NativeImageFormat? _coverFormat(String name) => switch (name.toLowerCase()) {
  final lower when lower.endsWith('.tlg') => _NativeImageFormat.tlg,
  final lower when lower.endsWith('.tga') => _NativeImageFormat.tga,
  _ => null,
};

class ProjectCoverImages {
  const ProjectCoverImages(this.path, this.engine);

  final String path;
  final GameEngineKind engine;

  Future<CoverImageCatalog> scan() => _scanInBackground(this);
}

Future<CoverImageCatalog> _scanInBackground(ProjectCoverImages source) =>
    Isolate.run(() => _scan(source));

class CoverImageCatalog {
  const CoverImageCatalog(this.images, this.skippedArchives);

  final List<ProjectCoverImage> images;
  final List<String> skippedArchives;
}

class ProjectCoverImage {
  const ProjectCoverImage._({
    required this.name,
    required this.filePath,
    this.archiveName,
    this.size,
    this._segments,
    this.pfsName,
    this.pfsEncoding,
    this._nativeFormat,
    this._palRoot,
    this.katzeEntry = -1,
  });

  final String name;
  final String? archiveName;
  final String filePath;
  final int? size;
  final List<_Segment>? _segments;
  final String? pfsName;
  final String? pfsEncoding;
  final _NativeImageFormat? _nativeFormat;
  final String? _palRoot;
  final int katzeEntry;

  Future<CoverImageData?> read() => _readInBackground(this);
}

class CoverImageData {
  const CoverImageData(this.bytes, {this.width = 0, this.height = 0});

  final Uint8List bytes;
  final int width;
  final int height;
}

Future<CoverImageData?> _readInBackground(ProjectCoverImage image) =>
    Isolate.run(() {
      try {
        final format = image._nativeFormat;
        if (format == _NativeImageFormat.hg3) {
          return _decodeHg3(image.filePath, image.katzeEntry);
        }
        final bytes = _readImage(image);
        if (bytes == null) return null;
        if (format == _NativeImageFormat.pal && _isPgd3(bytes)) {
          return _decodePalDelta(image, bytes);
        }
        return format == null
            ? CoverImageData(bytes)
            : _decodeNative(format, bytes);
      } on Exception {
        return null;
      } on ArgumentError {
        return null;
      } on StateError {
        return null;
      }
    });

Uint8List? _readImage(ProjectCoverImage image) {
  try {
    final pfs = image.pfsName;
    if (pfs != null) {
      final bridge = PfsBridge();
      final archive = bridge.openWithEncoding(
        image.filePath,
        image.pfsEncoding!,
      );
      if (archive == nullptr) return null;
      try {
        final size = bridge.fileSize(archive, pfs);
        if (size != image.size || size <= 0 || size > _maxImageBytes) {
          return null;
        }
        final buffer = malloc.allocate<Uint8>(size);
        try {
          if (bridge.read(archive, pfs, 0, buffer, size) != size) return null;
          return Uint8List.fromList(buffer.asTypedList(size));
        } finally {
          malloc.free(buffer);
        }
      } finally {
        bridge.close(archive);
      }
    }
    final file = File(image.filePath).openSync();
    try {
      final segments = image._segments;
      if (segments == null) {
        final size = file.lengthSync();
        return size > 0 && size <= _maxImageBytes
            ? _readExactly(file, size)
            : null;
      }
      final output = Uint8List(image.size!);
      var offset = 0;
      for (final segment in segments) {
        file.setPositionSync(segment.offset);
        var bytes = _readExactly(file, segment.packed);
        if (segment.compressed) bytes = _inflate(bytes, segment.unpacked);
        output.setRange(offset, offset + bytes.length, bytes);
        offset += bytes.length;
      }
      return offset == output.length ? output : null;
    } finally {
      file.closeSync();
    }
  } on Exception {
    return null;
  }
}

Future<CoverImageCatalog> _scan(ProjectCoverImages source) async {
  final images = <ProjectCoverImage>[];
  final skipped = <String>[];
  final archives = <String>[];
  final input = File(source.path);
  final isArchive = await input.exists();
  final root = isArchive ? input.parent : Directory(source.path);
  final rootPrefix = root.path.endsWith(Platform.pathSeparator)
      ? root.path
      : '${root.path}${Platform.pathSeparator}';
  final archiveSuffix = switch (source.engine) {
    GameEngineKind.art3m1s => RegExp(r'\.pfs(?:\.\d{3})?$'),
    GameEngineKind.sena => RegExp(r'\.pac$'),
    GameEngineKind.krkr => RegExp(r'\.xp3$'),
    GameEngineKind.ethornell => RegExp(r'\.arc$'),
    GameEngineKind.katze => RegExp(r'\.int$'),
    GameEngineKind.rfvp => RegExp(r'\.bin$'),
    GameEngineKind.siglus ||
    GameEngineKind.renpy ||
    GameEngineKind.rnscripter => RegExp(r'(?!)'),
  };
  if (isArchive && source.engine != GameEngineKind.art3m1s) {
    archives.add(input.path);
  } else {
    final pfsStem = isArchive
        ? _basename(
            input.path,
          ).toLowerCase().replaceFirst(RegExp(r'\.\d{3}$'), '')
        : null;
    final searchRoot = source.engine == GameEngineKind.renpy
        ? RenpyInstallation.find(
                root,
                await root.list(followLinks: false).toList(),
              )?.assets ??
              root
        : root;
    await for (final entity in searchRoot.list(
      recursive: !isArchive,
      followLinks: false,
    )) {
      if (entity is! File || _basename(entity.path).startsWith('.')) continue;
      final relative = entity.path
          .substring(rootPrefix.length)
          .replaceAll('\\', '/');
      if (archiveSuffix.hasMatch(relative.toLowerCase())) {
        if (pfsStem == null ||
            relative.toLowerCase().replaceFirst(RegExp(r'\.\d{3}$'), '') ==
                pfsStem) {
          archives.add(entity.path);
        }
      } else if (!isArchive) {
        final lower = relative.toLowerCase();
        final native = switch (source.engine) {
          GameEngineKind.sena
              when lower.endsWith('.pgd') ||
                  lower.endsWith('.tga') ||
                  (!_basename(lower).contains('.') &&
                      await _hasPalMagic(entity)) =>
            _NativeImageFormat.pal,
          GameEngineKind.siglus when lower.endsWith('.g00') =>
            _NativeImageFormat.g00,
          GameEngineKind.katze when lower.endsWith('.hg3') =>
            _NativeImageFormat.hg3,
          GameEngineKind.rfvp when await _hasNvsgMagic(entity) =>
            _NativeImageFormat.nvsg,
          _ => _coverFormat(lower),
        };
        if (_isImage(relative) || native != null) {
          images.add(
            ProjectCoverImage._(
              name: relative,
              filePath: entity.path,
              nativeFormat: native,
              palRoot: native == _NativeImageFormat.pal ? root.path : null,
            ),
          );
        }
      }
    }
  }
  for (final archive in archives) {
    final displayName = archive.startsWith(rootPrefix)
        ? archive.substring(rootPrefix.length).replaceAll('\\', '/')
        : _basename(archive);
    try {
      final entries = switch (source.engine) {
        GameEngineKind.art3m1s => _pfsImages(archive, displayName),
        GameEngineKind.sena => _pacImages(archive, displayName, root.path),
        GameEngineKind.krkr => _xp3Images(archive, displayName),
        GameEngineKind.katze => _katzeImages(archive, displayName),
        GameEngineKind.rfvp => _rfvpImages(archive, displayName),
        GameEngineKind.siglus ||
        GameEngineKind.renpy ||
        GameEngineKind.rnscripter ||
        GameEngineKind.ethornell => null,
      };
      if (entries == null) {
        skipped.add(displayName);
      } else {
        images.addAll(entries);
      }
    } on Exception {
      skipped.add(displayName);
    } on ArgumentError {
      skipped.add(displayName);
    } on StateError {
      skipped.add(displayName);
    }
  }
  int score(ProjectCoverImage image) {
    final name = _basename(image.name).toLowerCase();
    return (RegExp(
              r'cover|title|opening|poster|package|タイトル|表紙|封面',
            ).hasMatch(name)
            ? 0
            : 2) +
        (image.archiveName == null ? 1 : 0);
  }

  images.sort((a, b) {
    final priority = score(a).compareTo(score(b));
    if (priority != 0) return priority;
    final name = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    return name == 0
        ? (a.archiveName ?? '').compareTo(b.archiveName ?? '')
        : name;
  });
  skipped.sort();
  return CoverImageCatalog(images, skipped);
}

Uint8List _readExactly(RandomAccessFile file, int length) {
  final bytes = file.readSync(length);
  if (bytes.length != length) throw const FormatException('Truncated resource');
  return bytes;
}
