import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../adaptive/ps5_chrome.dart';
import '../adaptive/ps5_sounds.dart';
import '../controllers/ps5_input.dart';

Future<({int width, int height})?> showRenderResolutionDialog(
  BuildContext context, {
  required int width,
  required int height,
}) async {
  if (usesPs5Chrome(context)) {
    return showPs5RenderResolutionDialog(
      context,
      width: width,
      height: height,
    );
  }
  final widthController = TextEditingController(text: width.toString());
  final heightController = TextEditingController(text: height.toString());
  String? error;
  try {
    return await showDialog<({int width, int height})>(
      context: context,
      builder: (dialogContext) => Theme(
        data: ThemeData(brightness: MediaQuery.platformBrightnessOf(context)),
        child: StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('自定义输出分辨率'),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: widthController,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(labelText: '宽度'),
                        ),
                      ),
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 12),
                        child: Text('×'),
                      ),
                      Expanded(
                        child: TextField(
                          controller: heightController,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(labelText: '高度'),
                        ),
                      ),
                    ],
                  ),
                  if (error != null) ...[
                    const SizedBox(height: 12),
                    Text(error!, style: const TextStyle(color: Colors.red)),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final parsedWidth = int.tryParse(widthController.text.trim());
                  final parsedHeight = int.tryParse(
                    heightController.text.trim(),
                  );
                  if (parsedWidth == null ||
                      parsedHeight == null ||
                      parsedWidth <= 0 ||
                      parsedHeight <= 0 ||
                      parsedWidth > 16384 ||
                      parsedHeight > 16384) {
                    setDialogState(() => error = '请输入 1–16384 范围内的宽度和高度');
                    return;
                  }
                  Navigator.pop(dialogContext, (
                    width: parsedWidth,
                    height: parsedHeight,
                  ));
                },
                child: const Text('确定'),
              ),
            ],
          ),
        ),
      ),
    );
  } finally {
    widthController.dispose();
    heightController.dispose();
  }
}

Future<({int width, int height})?> showPs5RenderResolutionDialog(
  BuildContext context, {
  required int width,
  required int height,
}) {
  return showGeneralDialog<({int width, int height})>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭',
    barrierColor: const Color(0xAA000000),
    transitionDuration: const Duration(milliseconds: 170),
    pageBuilder: (ctx, animation, secondaryAnimation) =>
        _Ps5ResolutionDialog(width: width, height: height),
    transitionBuilder: (ctx, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.97, end: 1).animate(curved),
          child: child,
        ),
      );
    },
  );
}

class _Ps5ResolutionDialog extends StatefulWidget {
  const _Ps5ResolutionDialog({required this.width, required this.height});

  final int width;
  final int height;

  @override
  State<_Ps5ResolutionDialog> createState() => _Ps5ResolutionDialogState();
}

class _Ps5ResolutionDialogState extends State<_Ps5ResolutionDialog> {
  late final TextEditingController _width = TextEditingController(
    text: '${widget.width}',
  );
  late final TextEditingController _height = TextEditingController(
    text: '${widget.height}',
  );
  String? _error;

  @override
  void dispose() {
    _width.dispose();
    _height.dispose();
    super.dispose();
  }

  void _submit() {
    final width = int.tryParse(_width.text.trim());
    final height = int.tryParse(_height.text.trim());
    if (width == null ||
        height == null ||
        width < 1 ||
        height < 1 ||
        width > 16384 ||
        height > 16384) {
      setState(() => _error = '分辨率必须在 1 到 16384 之间');
      return;
    }
    Navigator.of(context).pop((width: width, height: height));
  }

  @override
  Widget build(BuildContext context) {
    final maxWidth = math.min(
      520.0,
      math.max(0.0, MediaQuery.sizeOf(context).width - 48),
    );
    return Focus(
      canRequestFocus: false,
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
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth),
            child: Ps5MenuPanel(
              width: maxWidth,
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      '自定义输出分辨率',
                      style: TextStyle(
                        color: Ps5Colors.text,
                        fontSize: 21,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 20),
                    Row(
                      children: [
                        Expanded(
                          child: Ps5Field(
                            controller: _width,
                            label: '宽度',
                            hintText: '2560',
                            autofocus: true,
                            keyboardType: TextInputType.number,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Ps5Field(
                            controller: _height,
                            label: '高度',
                            hintText: '1440',
                            keyboardType: TextInputType.number,
                          ),
                        ),
                      ],
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 11),
                      Text(
                        _error!,
                        style: const TextStyle(
                          color: Ps5Colors.danger,
                          fontSize: 12,
                        ),
                      ),
                    ],
                    const SizedBox(height: 24),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Ps5Button(
                          sound: Ps5UiSound.back,
                          onPressed: () => Navigator.of(context).pop(),
                          child: const Text('取消'),
                        ),
                        const SizedBox(width: 10),
                        Ps5Button(
                          primary: true,
                          onPressed: _submit,
                          child: const Text('应用'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
