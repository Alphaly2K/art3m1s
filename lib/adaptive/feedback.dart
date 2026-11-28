import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';

import 'ps5_chrome.dart';

/// 轻量提示。
///
/// 普通模式沿用平台提示，大屏幕模式使用独立通知。
void notify(BuildContext context, String message) {
  if (usesPs5Chrome(context)) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay != null) _showBigScreenToast(overlay, message);
    return;
  }
  final messenger = MiuixTheme.maybeOf(context) == null
      ? ScaffoldMessenger.maybeOf(context)
      : null;
  if (messenger != null) {
    messenger.showSnackBar(SnackBar(content: Text(message)));
    return;
  }
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;

  late final OverlayEntry entry;
  entry = OverlayEntry(builder: (_) => _Toast(message: message));
  overlay.insert(entry);
  Timer(const Duration(milliseconds: 2400), () {
    if (entry.mounted) entry.remove();
  });
}

final _bigScreenToasts = Expando<VoidCallback>();

void _showBigScreenToast(OverlayState overlay, String message) {
  _bigScreenToasts[overlay]?.call();
  final entry = OverlayEntry(builder: (_) => _BigScreenToast(message: message));
  late final Timer timeout;
  void close() {
    timeout.cancel();
    _bigScreenToasts[overlay] = null;
    entry
      ..remove()
      ..dispose();
  }

  _bigScreenToasts[overlay] = close;
  overlay.insert(entry);
  timeout = Timer(const Duration(milliseconds: 3200), close);
}

class _BigScreenToast extends StatelessWidget {
  const _BigScreenToast({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: SafeArea(
          bottom: false,
          minimum: const EdgeInsets.fromLTRB(24, 76, 24, 0),
          child: Align(
            alignment: AlignmentDirectional.topEnd,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 392),
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: reduceMotion ? 1.0 : 0.0, end: 1.0),
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                builder: (context, value, child) => Opacity(
                  opacity: value,
                  child: Transform.translate(
                    offset: Offset(0, -8 * (1 - value)),
                    child: child,
                  ),
                ),
                child: Semantics(
                  liveRegion: true,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Ps5Colors.panelStrong,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Ps5Colors.line),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x66000000),
                          blurRadius: 20,
                          offset: Offset(0, 7),
                        ),
                      ],
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 13,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.info_outline_rounded,
                            size: 20,
                            color: Ps5Colors.accent,
                          ),
                          const SizedBox(width: 12),
                          Flexible(
                            child: Text(
                              message,
                              style: const TextStyle(
                                color: Ps5Colors.text,
                                decoration: TextDecoration.none,
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                                height: 1.35,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 不可交互的长任务进度层；用于 SAF 复制等不能瞬间完成的操作。
class BlockingProgressController {
  BlockingProgressController._(this._entry, this._message);

  OverlayEntry? _entry;
  final ValueNotifier<String> _message;

  void update(String message) {
    if (_entry == null) return;
    _message.value = message;
  }

  void close() {
    final entry = _entry;
    if (entry == null) return;
    _entry = null;
    if (entry.mounted) entry.remove();
    _message.dispose();
  }
}

BlockingProgressController? showBlockingProgress(
  BuildContext context, {
  required String title,
  required String message,
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return null;
  final miuix = MiuixTheme.maybeOf(context) != null;
  final notifier = ValueNotifier(message);
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => Positioned.fill(
      child: Stack(
        children: [
          const ModalBarrier(dismissible: false, color: Color(0x55000000)),
          Center(
            child: _ProgressCard(title: title, message: notifier, miuix: miuix),
          ),
        ],
      ),
    ),
  );
  overlay.insert(entry);
  return BlockingProgressController._(entry, notifier);
}

class _ProgressCard extends StatelessWidget {
  const _ProgressCard({
    required this.title,
    required this.message,
    required this.miuix,
  });

  final String title;
  final ValueListenable<String> message;
  final bool miuix;

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.all(20),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (miuix)
            const MiuixInfiniteProgressIndicator()
          else
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
          const SizedBox(width: 16),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 5),
                ValueListenableBuilder<String>(
                  valueListenable: message,
                  builder: (context, value, _) => Text(value),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 360),
      child: miuix ? MiuixCard(child: content) : Card(child: content),
    );
  }
}

class _Toast extends StatelessWidget {
  final String message;

  const _Toast({required this.message});

  @override
  Widget build(BuildContext context) {
    final dark = MediaQuery.platformBrightnessOf(context) == Brightness.dark;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 48,
      child: IgnorePointer(
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              color: dark ? const Color(0xEE3A3A3C) : const Color(0xEE2C2C2E),
              borderRadius: BorderRadius.circular(10),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x33000000),
                  blurRadius: 12,
                  offset: Offset(0, 4),
                ),
              ],
            ),
            child: Text(
              message,
              style: const TextStyle(
                color: Color(0xFFFFFFFF),
                fontSize: 13,
                decoration: TextDecoration.none,
                fontWeight: FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
