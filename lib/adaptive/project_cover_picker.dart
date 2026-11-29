import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controllers/ps5_input.dart';
import '../engine/assets/project_cover_images.dart';
import 'ps5_chrome.dart';

Future<Uint8List?> showProjectCoverPicker(
  BuildContext context,
  ProjectCoverImages source,
) {
  final bigScreen = usesPs5Chrome(context);
  return showDialog<Uint8List>(
    context: context,
    builder: (context) =>
        _ProjectCoverPicker(source: source, bigScreen: bigScreen),
  );
}

class _ProjectCoverPicker extends StatefulWidget {
  const _ProjectCoverPicker({required this.source, required this.bigScreen});

  final ProjectCoverImages source;
  final bool bigScreen;

  @override
  State<_ProjectCoverPicker> createState() => _ProjectCoverPickerState();
}

class _ProjectCoverPickerState extends State<_ProjectCoverPicker> {
  static const _pageSize = 12;
  late final Future<CoverImageCatalog> _catalog = widget.source.scan();
  final Map<ProjectCoverImage, Future<Uint8List?>> _thumbnails = {};
  Future<void> _thumbnailQueue = Future<void>.value();
  int _thumbnailGeneration = 0;
  ProjectCoverImage? _selected;
  Future<Uint8List?>? _preview;
  final _search = TextEditingController();
  String _query = '';
  int _page = 0;

  void _select(ProjectCoverImage image) {
    setState(() {
      _selected = image;
      _preview = _coverPng(image, 1024);
    });
  }

  Future<Uint8List?> _thumbnail(ProjectCoverImage image) {
    return _thumbnails.putIfAbsent(image, () {
      final generation = _thumbnailGeneration;
      final result = _thumbnailQueue.then((_) {
        if (!mounted || generation != _thumbnailGeneration) return null;
        return _coverPng(image, 144);
      });
      _thumbnailQueue = result.then<void>((_) {});
      return result;
    });
  }

  void _resetThumbnails() {
    _thumbnailGeneration++;
    _thumbnails.clear();
  }

  void _changePage(int page) {
    setState(() {
      _page = page;
      _resetThumbnails();
    });
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _searchChanged(String value) {
    setState(() {
      _query = value.toLowerCase().trim();
      _page = 0;
      _resetThumbnails();
      _selected = null;
      _preview = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final panel = Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880, maxHeight: 640),
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('从游戏资源选择封面', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 12),
              if (widget.bigScreen)
                Ps5Field(
                  controller: _search,
                  label: '搜索图片',
                  hintText: '图片名或数据包名',
                  onChanged: _searchChanged,
                )
              else
                TextField(
                  controller: _search,
                  autofocus: true,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: '搜索图片名或数据包名',
                  ),
                  onChanged: _searchChanged,
                ),
              const SizedBox(height: 8),
              Expanded(
                child: FutureBuilder<CoverImageCatalog>(
                  future: _catalog,
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return const Center(child: Text('无法读取游戏资源'));
                    }
                    final catalog = snapshot.data;
                    if (catalog == null) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    return _results(catalog);
                  },
                ),
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    autofocus: widget.bigScreen,
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FutureBuilder<Uint8List?>(
                    future: _preview,
                    builder: (context, snapshot) => FilledButton(
                      onPressed:
                          snapshot.connectionState == ConnectionState.done &&
                              snapshot.data != null
                          ? () => Navigator.of(context).pop(snapshot.data)
                          : null,
                      child: const Text('用作封面'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (!widget.bigScreen) return panel;
    return Shortcuts(
      shortcuts: ps5GamepadShortcuts,
      child: Actions(
        actions: {
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (_) => Navigator.of(context).pop(),
          ),
        },
        child: panel,
      ),
    );
  }

  Widget _results(CoverImageCatalog catalog) {
    final matches = _query.isEmpty
        ? catalog.images
        : catalog.images
              .where(
                (entry) =>
                    entry.name.toLowerCase().contains(_query) ||
                    (entry.archiveName?.toLowerCase().contains(_query) ??
                        false),
              )
              .toList(growable: false);
    final results = matches
        .skip(_page * _pageSize)
        .take(_pageSize)
        .toList(growable: false);
    final pages = (matches.length + _pageSize - 1) ~/ _pageSize;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (catalog.skippedArchives.isNotEmpty)
          Tooltip(
            message: catalog.skippedArchives.join('\n'),
            child: Text('${catalog.skippedArchives.length} 个数据包暂无法读取'),
          ),
        if (matches.isEmpty)
          Expanded(
            child: Center(
              child: Text(_query.isEmpty ? '游戏资源中没有可预览的图片' : '没有匹配的图片'),
            ),
          )
        else ...[
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final list = ListView.builder(
                  key: ValueKey((_page, _query)),
                  itemCount: results.length,
                  itemBuilder: (context, index) {
                    final image = results[index];
                    return ListTile(
                      key: ValueKey(image),
                      selected: image == _selected,
                      leading: SizedBox(
                        width: 54,
                        height: 42,
                        child: FutureBuilder<Uint8List?>(
                          future: _thumbnail(image),
                          builder: (context, snapshot) => snapshot.data == null
                              ? const Icon(Icons.image_outlined)
                              : Image.memory(
                                  snapshot.data!,
                                  fit: BoxFit.cover,
                                  excludeFromSemantics: true,
                                ),
                        ),
                      ),
                      title: Text(
                        image.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        image.archiveName ?? '游戏目录',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => _select(image),
                    );
                  },
                );
                final preview = FutureBuilder<Uint8List?>(
                  future: _preview,
                  builder: (context, snapshot) {
                    if (_selected == null) {
                      return const Center(child: Text('选择一张图片预览'));
                    }
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (snapshot.data == null) {
                      return const Center(child: Text('无法解码这张图片'));
                    }
                    return Image.memory(
                      snapshot.data!,
                      key: ValueKey(_selected),
                      fit: BoxFit.contain,
                    );
                  },
                );
                if (constraints.maxWidth < 540) {
                  return Column(
                    children: [
                      if (_selected != null) Expanded(flex: 1, child: preview),
                      Expanded(flex: 2, child: list),
                    ],
                  );
                }
                return Row(
                  children: [
                    Flexible(child: list),
                    const VerticalDivider(),
                    Expanded(child: preview),
                  ],
                );
              },
            ),
          ),
          if (pages > 1)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: '上一页',
                  onPressed: _page > 0 ? () => _changePage(_page - 1) : null,
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('${_page + 1} / $pages'),
                IconButton(
                  tooltip: '下一页',
                  onPressed: _page + 1 < pages
                      ? () => _changePage(_page + 1)
                      : null,
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
        ],
      ],
    );
  }
}

Future<Uint8List?> _coverPng(ProjectCoverImage source, int maxSide) async {
  try {
    final image = await source.read();
    if (image == null) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(image.bytes);
    try {
      final descriptor = image.width == 0
          ? await ui.ImageDescriptor.encoded(buffer)
          : ui.ImageDescriptor.raw(
              buffer,
              width: image.width,
              height: image.height,
              pixelFormat: ui.PixelFormat.rgba8888,
            );
      try {
        final width = descriptor.width;
        final height = descriptor.height;
        if (width <= 0 || height <= 0 || width * height > 16 * 1024 * 1024) {
          return null;
        }
        final codec = await descriptor.instantiateCodec(
          targetWidth: width >= height && width > maxSide ? maxSide : null,
          targetHeight: height > width && height > maxSide ? maxSide : null,
        );
        try {
          final frame = await codec.getNextFrame();
          try {
            return (await frame.image.toByteData(
              format: ui.ImageByteFormat.png,
            ))?.buffer.asUint8List();
          } finally {
            frame.image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  } on Exception {
    return null;
  }
}
