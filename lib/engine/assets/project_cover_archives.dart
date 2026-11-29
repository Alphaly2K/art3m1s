part of 'project_cover_images.dart';

List<ProjectCoverImage>? _pfsImages(String path, String displayName) {
  final bridge = PfsBridge();
  const encoding = 'Shift_JIS';
  var layer = bridge.openWithEncoding(path, encoding);
  if (layer == nullptr) return null;
  var selectedEncoding = encoding;
  try {
    final utf8Layer = bridge.openWithEncoding(path, 'UTF-8');
    if (utf8Layer != nullptr) {
      var badName = false;
      for (var i = 0; i < bridge.entryCount(utf8Layer); i++) {
        if (bridge.entryPath(utf8Layer, i)?.contains('\uFFFD') ?? true) {
          badName = true;
          break;
        }
      }
      if (badName) {
        bridge.close(utf8Layer);
      } else {
        bridge.close(layer);
        layer = utf8Layer;
        selectedEncoding = 'UTF-8';
      }
    }
    final images = <ProjectCoverImage>[];
    final count = bridge.entryCount(layer);
    for (var index = 0; index < count; index++) {
      final rawName = bridge.entryPath(layer, index);
      if (rawName == null) continue;
      final name = ProjectVfs.normalizeRelativePath(rawName);
      if (name == null) continue;
      final format = _coverFormat(name);
      if (!_isImage(name) && format == null) continue;
      final size =
          bridge.entrySize(layer, index) ?? bridge.fileSize(layer, rawName);
      if (size <= 0 || size > _maxImageBytes) continue;
      images.add(
        ProjectCoverImage._(
          name: name,
          filePath: path,
          archiveName: displayName,
          size: size,
          pfsName: rawName,
          pfsEncoding: selectedEncoding,
          nativeFormat: format,
        ),
      );
    }
    return images;
  } finally {
    bridge.close(layer);
  }
}

const _maxIndexBytes = 32 * 1024 * 1024;
const _pacHeaderSize = 0x0c + 255 * 8;
const _pacStride = 40;

List<ProjectCoverImage> _pacImages(
  String path,
  String displayName,
  String root, {
  bool Function(String)? matches,
}) {
  final file = File(path).openSync();
  try {
    final length = file.lengthSync();
    final buckets = ByteData.sublistView(_readExactly(file, _pacHeaderSize));
    final ranges = <(int, int)>[];
    var recordCount = 0;
    for (var i = 0; i < 255; i++) {
      final offset = 0x0c + i * 8;
      final first = buckets.getUint32(offset, Endian.little);
      final count = buckets.getUint32(offset + 4, Endian.little);
      if (count == 0) continue;
      if (first + count > recordCount) recordCount = first + count;
      ranges.add((first, count));
    }
    final tableSize = recordCount * _pacStride;
    final dataStart = _pacHeaderSize + tableSize;
    if (tableSize > _maxIndexBytes || dataStart > length) {
      throw const FormatException('Invalid PAC index');
    }
    final records = _readExactly(file, tableSize);
    final data = ByteData.sublistView(records);
    final images = <ProjectCoverImage>[];
    final visited = <int>{};
    for (final (first, count) in ranges) {
      for (var index = first; index < first + count; index++) {
        if (!visited.add(index)) continue;
        final start = index * _pacStride;
        var end = start;
        while (end < start + 32 && records[end] != 0) {
          end++;
        }
        final rawName = Uint8List.sublistView(records, start, end);
        final name = ProjectVfs.normalizeRelativePath(
          ProjectCharset.decode(rawName, 'Shift_JIS'),
        );
        if (name == null || (matches != null && !matches(name))) continue;
        final size = data.getUint32(start + 32, Endian.little);
        final offset = data.getUint32(start + 36, Endian.little);
        if (size <= 0 ||
            size > _maxImageBytes ||
            offset < dataStart ||
            offset + size > length) {
          continue;
        }
        final lower = name.toLowerCase();
        var native = lower.endsWith('.pgd') || lower.endsWith('.tga')
            ? _NativeImageFormat.pal
            : _coverFormat(lower);
        if (native == null && !_isImage(name)) {
          if (_basename(lower).contains('.') || size < 4) continue;
          file.setPositionSync(offset);
          if (!_palMagic(_readExactly(file, 4))) continue;
          native = _NativeImageFormat.pal;
        }
        images.add(
          ProjectCoverImage._(
            name: name,
            filePath: path,
            archiveName: displayName,
            size: size,
            segments: [_Segment(offset, size, size, false)],
            nativeFormat: native,
            palRoot: root,
          ),
        );
      }
    }
    return images;
  } finally {
    file.closeSync();
  }
}

class _Segment {
  const _Segment(this.offset, this.packed, this.unpacked, this.compressed);

  final int offset;
  final int packed;
  final int unpacked;
  final bool compressed;
}

const _xp3Magic = [
  0x58,
  0x50,
  0x33,
  0x0d,
  0x0a,
  0x20,
  0x0a,
  0x1a,
  0x8b,
  0x67,
  0x01,
];

List<ProjectCoverImage>? _xp3Images(String path, String displayName) {
  final file = File(path).openSync();
  try {
    final length = file.lengthSync();
    final signature = _readExactly(file, _xp3Magic.length);
    for (var i = 0; i < signature.length; i++) {
      if (signature[i] != _xp3Magic[i]) return null;
    }
    int readU64() =>
        ByteData.sublistView(_readExactly(file, 8)).getUint64(0, Endian.little);
    final images = <ProjectCoverImage>[];
    final seen = <int>{};
    var budget = _maxIndexBytes;
    while (true) {
      final offset = readU64();
      if (offset < 19 ||
          offset >= length ||
          !seen.add(offset) ||
          seen.length > 128) {
        throw const FormatException('Invalid XP3 index offset');
      }
      file.setPositionSync(offset);
      final flag = _readExactly(file, 1).single;
      final method = flag & 7;
      if (method > 1) return null;
      final packed = readU64();
      final unpacked = method == 1 ? readU64() : packed;
      if (packed < 0 ||
          packed > _maxIndexBytes ||
          unpacked < 0 ||
          unpacked > budget) {
        throw const FormatException('XP3 index exceeds limits');
      }
      budget -= unpacked;
      final bytes = _readExactly(file, packed);
      _readXp3Index(
        method == 1 ? _inflate(bytes, unpacked) : bytes,
        path,
        displayName,
        length,
        images,
      );
      if (flag & 0x80 == 0) break;
    }
    return images;
  } finally {
    file.closeSync();
  }
}

Iterable<(String, Uint8List)> _xp3Chunks(Uint8List bytes) sync* {
  final header = ByteData.sublistView(bytes);
  var position = 0;
  while (position < bytes.length) {
    if (bytes.length - position < 12) {
      throw const FormatException('Truncated XP3 chunk');
    }
    final size = header.getUint64(position + 4, Endian.little);
    final start = position + 12;
    if (size < 0 || size > bytes.length - start) {
      throw const FormatException('Invalid XP3 chunk size');
    }
    yield (
      String.fromCharCodes(bytes, position, position + 4),
      Uint8List.sublistView(bytes, start, start + size),
    );
    position = start + size;
  }
}

void _readXp3Index(
  Uint8List index,
  String path,
  String displayName,
  int length,
  List<ProjectCoverImage> images,
) {
  for (final (type, file) in _xp3Chunks(index)) {
    if (type != 'File') continue;
    Uint8List? entryInfo;
    Uint8List? segmentTable;
    for (final (tag, chunk) in _xp3Chunks(file)) {
      if (tag == 'info') entryInfo = chunk;
      if (tag == 'segm') segmentTable = chunk;
    }
    if (entryInfo == null ||
        entryInfo.length < 22 ||
        segmentTable == null ||
        segmentTable.length % 28 != 0) {
      continue;
    }
    final info = ByteData.sublistView(entryInfo);
    if (info.getUint32(0, Endian.little) & 0x80000000 != 0) continue;
    final size = info.getUint64(4, Endian.little);
    final count = info.getUint16(20, Endian.little);
    if (size <= 0 || size > _maxImageBytes || 22 + 2 * count > entryInfo.length) {
      continue;
    }
    final name = ProjectVfs.normalizeRelativePath(
      String.fromCharCodes([
        for (var i = 0; i < count; i++)
          info.getUint16(22 + 2 * i, Endian.little),
      ]),
    );
    if (name == null) continue;
    final format = _coverFormat(name);
    if (!_isImage(name) && format == null) continue;
    final table = ByteData.sublistView(segmentTable);
    final segments = <_Segment>[];
    var total = 0;
    var totalPacked = 0;
    for (var pos = 0; pos < segmentTable.length; pos += 28) {
      final method = table.getUint32(pos, Endian.little);
      final offset = table.getUint64(pos + 4, Endian.little);
      final unpacked = table.getUint64(pos + 12, Endian.little);
      final packed = table.getUint64(pos + 20, Endian.little);
      if (method > 1 ||
          offset < 19 ||
          offset > length ||
          unpacked <= 0 ||
          unpacked > size - total ||
          packed <= 0 ||
          packed > length - offset ||
          packed > _maxImageBytes - totalPacked ||
          (method == 0 && packed != unpacked)) {
        break;
      }
      total += unpacked;
      totalPacked += packed;
      segments.add(_Segment(offset, packed, unpacked, method == 1));
    }
    if (total != size || segments.length * 28 != segmentTable.length) continue;
    images.add(
      ProjectCoverImage._(
        name: name,
        filePath: path,
        archiveName: displayName,
        size: size,
        segments: segments,
        nativeFormat: format,
      ),
    );
  }
}

Uint8List _inflate(Uint8List bytes, int expected) {
  final output = _BoundedOutput(expected);
  final decoder = zlib.decoder.startChunkedConversion(
    ByteConversionSink.from(output),
  );
  decoder.add(bytes);
  decoder.close();
  if (output.length != expected) {
    throw const FormatException('Unexpected decompressed size');
  }
  return output.bytes;
}

class _BoundedOutput implements Sink<List<int>> {
  _BoundedOutput(int size) : bytes = Uint8List(size);

  final Uint8List bytes;
  int length = 0;

  @override
  void add(List<int> data) {
    if (data.length > bytes.length - length) {
      throw const FormatException('Decompressed data exceeds size');
    }
    bytes.setRange(length, length + data.length, data);
    length += data.length;
  }

  @override
  void close() {}
}

bool _nvsgMagic(Uint8List bytes) =>
    bytes.length == 4 && String.fromCharCodes(bytes) == 'hzc1';

Future<bool> _hasNvsgMagic(File file) async {
  try {
    final handle = await file.open();
    try {
      return _nvsgMagic(await handle.read(4));
    } finally {
      await handle.close();
    }
  } on FileSystemException {
    return false;
  }
}

List<ProjectCoverImage> _rfvpImages(String path, String displayName) {
  final file = File(path).openSync();
  try {
    final fileSize = file.lengthSync();
    final header = ByteData.sublistView(_readExactly(file, 8));
    final count = header.getUint32(0, Endian.little);
    final namesLength = header.getUint32(4, Endian.little);
    final indexLength = count * 12 + namesLength;
    final indexEnd = 8 + indexLength;
    if (indexLength > _maxIndexBytes || indexEnd > fileSize) {
      throw const FormatException('Invalid RFVP index');
    }
    final index = ByteData.sublistView(_readExactly(file, count * 12));
    final names = _readExactly(file, namesLength);
    final decodedNames = <int, String>{};
    var start = 0;
    for (var end = 0; end < names.length; end++) {
      if (names[end] != 0) continue;
      final raw = Uint8List.sublistView(names, start, end);
      try {
        decodedNames[start] = utf8.decode(raw);
      } on FormatException {
        decodedNames[start] = ProjectCharset.decode(raw, 'Shift_JIS');
      }
      start = end + 1;
    }
    final images = <ProjectCoverImage>[];
    for (
      var indexOffset = 0;
      indexOffset < index.lengthInBytes;
      indexOffset += 12
    ) {
      final nameOffset = index.getUint32(indexOffset, Endian.little);
      final offset = index.getUint32(indexOffset + 4, Endian.little);
      final size = index.getUint32(indexOffset + 8, Endian.little);
      if (offset < indexEnd ||
          size < 4 ||
          size > _maxImageBytes ||
          offset + size > fileSize) {
        continue;
      }
      final name = ProjectVfs.normalizeRelativePath(
        decodedNames[nameOffset] ?? '',
      );
      if (name == null) continue;
      var format = _coverFormat(name);
      if (format == null && !_isImage(name)) {
        file.setPositionSync(offset);
        if (!_nvsgMagic(_readExactly(file, 4))) continue;
        format = _NativeImageFormat.nvsg;
      }
      images.add(
        ProjectCoverImage._(
          name: name,
          filePath: path,
          archiveName: displayName,
          size: size,
          segments: [_Segment(offset, size, size, false)],
          nativeFormat: format,
        ),
      );
    }
    return images;
  } finally {
    file.closeSync();
  }
}

bool _isPgd3(Uint8List bytes) =>
    bytes.length >= 4 &&
    bytes[0] == 0x50 &&
    bytes[1] == 0x47 &&
    bytes[2] == 0x44 &&
    bytes[3] == 0x33;

bool _palMagic(Uint8List bytes) =>
    _isPgd3(bytes) ||
    (bytes.length >= 3 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x45 &&
        bytes[2] == 0x20);

Future<bool> _hasPalMagic(File file) async {
  try {
    final input = await file.open();
    try {
      return _palMagic(await input.read(4));
    } finally {
      await input.close();
    }
  } on FileSystemException {
    return false;
  }
}

Uint8List? _readPalBase(ProjectCoverImage image, String resource) {
  final name = ProjectVfs.normalizeRelativePath(resource)?.toLowerCase();
  final root = image._palRoot;
  if (name == null || root == null) return null;
  final candidateNames = {
    name,
    if (!_basename(name).contains('.')) '$name.pgd',
  };
  bool matches(String relative) =>
      candidateNames.contains(relative.toLowerCase());

  Uint8List? findInArchive(String path, String displayName) {
    try {
      for (final entry in _pacImages(
        path,
        displayName,
        root,
        matches: matches,
      )) {
        if (entry.filePath == image.filePath && entry.name == image.name) {
          continue;
        }
        final bytes = _readImage(entry);
        if (bytes != null) return bytes;
      }
    } on Exception {
      return null;
    }
    return null;
  }

  final origin = image.archiveName;
  if (origin != null) {
    final bytes = findInArchive(image.filePath, origin);
    if (bytes != null) return bytes;
  }
  final archives = <File>[];
  final directory = Directory(root);
  final prefix = directory.path.endsWith(Platform.pathSeparator)
      ? directory.path
      : '${directory.path}${Platform.pathSeparator}';
  for (final entry in directory.listSync(recursive: true, followLinks: false)) {
    if (entry is! File || entry.path == image.filePath) continue;
    final relative = entry.path.substring(prefix.length).replaceAll('\\', '/');
    if (matches(relative)) {
      final bytes = _readImage(
        ProjectCoverImage._(name: relative, filePath: entry.path),
      );
      if (bytes != null) return bytes;
    } else if (relative.toLowerCase().endsWith('.pac')) {
      archives.add(entry);
    }
  }
  archives.sort((a, b) => a.path.compareTo(b.path));
  for (final archive in archives) {
    final bytes = findInArchive(archive.path, _basename(archive.path));
    if (bytes != null) return bytes;
  }
  return null;
}
