part of 'project_cover_images.dart';

enum _NativeImageFormat { nvsg, g00, hg3, pal }

typedef _CoverSink = Void Function(Pointer<Uint8>, Size, Uint32, Uint32);
typedef _CoverEntry = Void Function(Size, Pointer<Uint8>, Size);
typedef _CoreDecode =
    Int32 Function(
      Uint32,
      Pointer<Uint8>,
      Size,
      Pointer<NativeFunction<_CoverSink>>,
    );
typedef _KatzeList =
    Int32 Function(Pointer<Utf8>, Pointer<NativeFunction<_CoverEntry>>);
typedef _KatzeDecode =
    Int32 Function(Pointer<Utf8>, Int32, Pointer<NativeFunction<_CoverSink>>);

List<ProjectCoverImage>? _katzeImages(String path, String displayName) {
  final library = openKatzeHostLibrary();
  final list = library
      .lookupFunction<
        _KatzeList,
        int Function(Pointer<Utf8>, Pointer<NativeFunction<_CoverEntry>>)
      >('katze_game_cover_list_v1');
  final images = <ProjectCoverImage>[];
  final callback = NativeCallable<_CoverEntry>.isolateLocal((
    index,
    name,
    length,
  ) {
    final text = ProjectVfs.normalizeRelativePath(
      utf8.decode(name.asTypedList(length), allowMalformed: true),
    );
    if (text == null) return;
    images.add(
      ProjectCoverImage._(
        name: text,
        filePath: path,
        archiveName: displayName,
        nativeFormat: _NativeImageFormat.hg3,
        katzeEntry: index,
      ),
    );
  });
  final file = path.toNativeUtf8();
  try {
    return list(file, callback.nativeFunction) == 1 ? images : null;
  } finally {
    malloc.free(file);
    callback.close();
  }
}

CoverImageData? _decodeHg3(String path, int entry) {
  final library = openKatzeHostLibrary();
  final decode = library
      .lookupFunction<
        _KatzeDecode,
        int Function(Pointer<Utf8>, int, Pointer<NativeFunction<_CoverSink>>)
      >('katze_game_cover_decode_v1');
  final file = path.toNativeUtf8();
  try {
    return _collectNative((sink) => decode(file, entry, sink));
  } finally {
    malloc.free(file);
  }
}

CoverImageData? _decodeNative(_NativeImageFormat format, Uint8List bytes) {
  final library = openEngineCoreLibrary();
  final decode = library
      .lookupFunction<
        _CoreDecode,
        int Function(
          int,
          Pointer<Uint8>,
          int,
          Pointer<NativeFunction<_CoverSink>>,
        )
      >('art3m1s_cover_decode_v1');
  final input = malloc.allocate<Uint8>(bytes.length);
  try {
    input.asTypedList(bytes.length).setAll(0, bytes);
    final kind = switch (format) {
      _NativeImageFormat.nvsg => 1,
      _NativeImageFormat.g00 => 2,
      _NativeImageFormat.pal => 3,
      _NativeImageFormat.hg3 => throw StateError('HG-3 uses the Katze host'),
    };
    return _collectNative((sink) => decode(kind, input, bytes.length, sink));
  } finally {
    malloc.free(input);
  }
}

CoverImageData? _collectNative(
  int Function(Pointer<NativeFunction<_CoverSink>>) decode,
) {
  CoverImageData? output;
  final callback = NativeCallable<_CoverSink>.isolateLocal((
    data,
    count,
    width,
    height,
  ) {
    if (count <= 0 || count > 64 * 1024 * 1024 || data == nullptr) return;
    if ((width != 0 || height != 0) && width * height * 4 != count) return;
    final bytes = Uint8List.fromList(data.asTypedList(count));
    if (width != 0) {
      // ImageDescriptor.raw takes premultiplied RGBA8.
      for (var i = 0; i < bytes.length; i += 4) {
        final alpha = bytes[i + 3];
        if (alpha == 255) continue;
        for (var channel = i; channel < i + 3; channel++) {
          bytes[channel] = (bytes[channel] * alpha + 127) ~/ 255;
        }
      }
    }
    output = CoverImageData(bytes, width: width, height: height);
  });
  try {
    return decode(callback.nativeFunction) == 1 ? output : null;
  } finally {
    callback.close();
  }
}
