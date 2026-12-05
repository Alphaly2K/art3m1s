import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controllers/ps5_input.dart';
import '../engine/assets/project_cover_images.dart';
import 'ps5_chrome.dart';
import 'ps5_sounds.dart';

Future<Uint8List?> showProjectCoverPicker(
  BuildContext context,
  ProjectCoverImages source,
) {
  final bigScreen = usesPs5Chrome(context);
  if (bigScreen) {
    return showGeneralDialog<Uint8List>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭',
      barrierColor: const Color(0xB8000000),
      transitionDuration: const Duration(milliseconds: 190),
      pageBuilder: (ctx, animation, secondaryAnimation) =>
          _ProjectCoverPicker(source: source, bigScreen: true),
      transitionBuilder: (ctx, animation, secondaryAnimation, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.975, end: 1).animate(curved),
            child: child,
          ),
        );
      },
    );
  }
  return showDialog<Uint8List>(
    context: context,
    builder: (context) =>
        _ProjectCoverPicker(source: source, bigScreen: false),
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
    if (widget.bigScreen) return _buildPs5Dialog(context);
    return Dialog(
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
  }

  Widget _buildPs5Dialog(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final width = math.min(1040.0, math.max(0.0, size.width - 48));
    final height = math.min(720.0, math.max(0.0, size.height - 48));
    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            ps5InputAction(event.logicalKey) == Ps5InputAction.back) {
          Ps5UiSounds.back();
          Navigator.of(context).pop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Center(
        child: SizedBox(
          width: width,
          height: height,
          child: Ps5MenuPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 74,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 22),
                    child: Row(
                      children: [
                        Ps5IconButton(
                          icon: Icons.close_rounded,
                          tooltip: '关闭',
                          sound: Ps5UiSound.back,
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Text(
                            '从游戏资源选择封面',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Ps5Colors.text,
                              fontSize: 22,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const Divider(height: 1, color: Color(0x32FFFFFF)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 10),
                  child: Ps5Field(
                    controller: _search,
                    label: '搜索图片',
                    hintText: '图片名或数据包名',
                    onChanged: _searchChanged,
                  ),
                ),
                Expanded(
                  child: FutureBuilder<CoverImageCatalog>(
                    future: _catalog,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return const Center(
                          child: Text(
                            '无法读取游戏资源',
                            style: TextStyle(
                              color: Ps5Colors.danger,
                              fontSize: 14,
                            ),
                          ),
                        );
                      }
                      final catalog = snapshot.data;
                      if (catalog == null) {
                        return const Center(
                          child: CircularProgressIndicator(
                            color: Ps5Colors.accent,
                            strokeWidth: 2.4,
                          ),
                        );
                      }
                      return _ps5Results(catalog);
                    },
                  ),
                ),
                const Divider(height: 1, color: Color(0x32FFFFFF)),
                SizedBox(
                  height: 72,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 22),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Ps5Button(
                          autofocus: true,
                          sound: Ps5UiSound.back,
                          onPressed: () => Navigator.of(context).pop(),
                          child: const Text('取消'),
                        ),
                        const SizedBox(width: 10),
                        FutureBuilder<Uint8List?>(
                          future: _preview,
                          builder: (context, snapshot) => Ps5Button(
                            primary: true,
                            onPressed:
                                snapshot.connectionState ==
                                        ConnectionState.done &&
                                    snapshot.data != null
                                ? () => Navigator.of(context).pop(snapshot.data)
                                : null,
                            child: const Text('用作封面'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _ps5Results(CoverImageCatalog catalog) {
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
    return Shortcuts(
      shortcuts: ps5GamepadShortcuts,
      child: Actions(
        actions: {
          Ps5PreviousSectionIntent: CallbackAction<Ps5PreviousSectionIntent>(
            onInvoke: (_) {
              if (_page > 0) {
                Ps5UiSounds.tick();
                _changePage(_page - 1);
              }
              return null;
            },
          ),
          Ps5NextSectionIntent: CallbackAction<Ps5NextSectionIntent>(
            onInvoke: (_) {
              if (_page + 1 < pages) {
                Ps5UiSounds.tick();
                _changePage(_page + 1);
              }
              return null;
            },
          ),
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 4, 24, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (catalog.skippedArchives.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Tooltip(
                    message: catalog.skippedArchives.join('\n'),
                    child: Text(
                      '${catalog.skippedArchives.length} 个数据包暂无法读取',
                      style: const TextStyle(
                        color: Ps5Colors.menuMuted,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              if (matches.isEmpty)
                Expanded(
                  child: Center(
                    child: Text(
                      _query.isEmpty ? '游戏资源中没有可预览的图片' : '没有匹配的图片',
                      style: const TextStyle(
                        color: Ps5Colors.textMuted,
                        fontSize: 14,
                      ),
                    ),
                  ),
                )
              else ...[
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final list = Scrollbar(
                        thumbVisibility: true,
                        child: ListView.builder(
                          key: ValueKey((_page, _query)),
                          padding: const EdgeInsets.only(right: 8),
                          itemCount: results.length,
                          itemBuilder: (context, index) {
                            final image = results[index];
                            return _Ps5CoverRow(
                              key: ValueKey(image),
                              image: image,
                              selected: image == _selected,
                              thumbnail: _thumbnail(image),
                              onTap: () => _select(image),
                            );
                          },
                        ),
                      );
                      final preview = Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0x66101620),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(color: Ps5Colors.line),
                        ),
                        child: FutureBuilder<Uint8List?>(
                          future: _preview,
                          builder: (context, snapshot) {
                            if (_selected == null) {
                              return const Center(
                                child: Text(
                                  '选择一张图片预览',
                                  style: TextStyle(
                                    color: Ps5Colors.textMuted,
                                    fontSize: 14,
                                  ),
                                ),
                              );
                            }
                            if (snapshot.connectionState !=
                                ConnectionState.done) {
                              return const Center(
                                child: CircularProgressIndicator(
                                  color: Ps5Colors.accent,
                                  strokeWidth: 2.4,
                                ),
                              );
                            }
                            if (snapshot.data == null) {
                              return const Center(
                                child: Text(
                                  '无法解码这张图片',
                                  style: TextStyle(
                                    color: Ps5Colors.danger,
                                    fontSize: 14,
                                  ),
                                ),
                              );
                            }
                            return Image.memory(
                              snapshot.data!,
                              key: ValueKey(_selected),
                              fit: BoxFit.contain,
                            );
                          },
                        ),
                      );
                      if (constraints.maxWidth < 540) {
                        return Column(
                          children: [
                            if (_selected != null)
                              Expanded(flex: 1, child: preview),
                            if (_selected != null) const SizedBox(height: 12),
                            Expanded(flex: 2, child: list),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(flex: 5, child: list),
                          const SizedBox(width: 18),
                          Expanded(flex: 6, child: preview),
                        ],
                      );
                    },
                  ),
                ),
                if (pages > 1) ...[
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Ps5IconButton(
                        icon: Icons.chevron_left_rounded,
                        tooltip: '上一页',
                        size: 38,
                        onPressed: _page > 0
                            ? () => _changePage(_page - 1)
                            : null,
                      ),
                      const SizedBox(width: 12),
                      Text(
                        '${_page + 1} / $pages',
                        style: const TextStyle(
                          color: Ps5Colors.textMuted,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Ps5IconButton(
                        icon: Icons.chevron_right_rounded,
                        tooltip: '下一页',
                        size: 38,
                        onPressed: _page + 1 < pages
                            ? () => _changePage(_page + 1)
                            : null,
                      ),
                    ],
                  ),
                ],
              ],
            ],
          ),
        ),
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

class _Ps5CoverRow extends StatefulWidget {
  const _Ps5CoverRow({
    super.key,
    required this.image,
    required this.selected,
    required this.thumbnail,
    required this.onTap,
  });

  final ProjectCoverImage image;
  final bool selected;
  final Future<Uint8List?> thumbnail;
  final VoidCallback onTap;

  @override
  State<_Ps5CoverRow> createState() => _Ps5CoverRowState();
}

class _Ps5CoverRowState extends State<_Ps5CoverRow> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.selected || _focused || _hovered;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: FocusableActionDetector(
        onFocusChange: (value) {
          if (value) Ps5UiSounds.tick();
          setState(() => _focused = value);
        },
        mouseCursor: SystemMouseCursors.click,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              Ps5UiSounds.confirm();
              widget.onTap();
              return null;
            },
          ),
        },
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            onTap: () {
              Ps5UiSounds.confirm();
              widget.onTap();
            },
            child: Stack(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: active
                        ? Ps5Colors.menuHighlight
                        : const Color(0x66101620),
                    borderRadius: BorderRadius.circular(2),
                    border: Border.all(
                      color: widget.selected
                          ? Ps5Colors.accent
                          : Colors.transparent,
                      width: widget.selected ? 1.2 : 0,
                    ),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 54,
                        height: 42,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(2),
                          child: FutureBuilder<Uint8List?>(
                            future: widget.thumbnail,
                            builder: (context, snapshot) => snapshot.data == null
                                ? const Icon(
                                    Icons.image_outlined,
                                    color: Ps5Colors.textMuted,
                                  )
                                : Image.memory(
                                    snapshot.data!,
                                    fit: BoxFit.cover,
                                    excludeFromSemantics: true,
                                  ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.image.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Ps5Colors.text,
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              widget.image.archiveName ?? '游戏目录',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Ps5Colors.menuMuted,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned.fill(
                  child: Ps5AnimatedFocusBorder(
                    active: _focused || _hovered,
                    borderRadius: 2,
                    strokeWidth: 1.5,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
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
