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

class _BigScreenToast extends StatefulWidget {
  const _BigScreenToast({required this.message});

  final String message;

  @override
  State<_BigScreenToast> createState() => _BigScreenToastState();
}

class _BigScreenToastState extends State<_BigScreenToast>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    reverseDuration: const Duration(milliseconds: 180),
  );
  late final Animation<double> _fade = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0.06, 0),
    end: Offset.zero,
  ).animate(_fade);
  Timer? _exitTimer;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = 1;
      return;
    }
    _controller.forward();
    _exitTimer = Timer(const Duration(milliseconds: 2980), () {
      if (mounted) _controller.reverse();
    });
  }

  @override
  void dispose() {
    _exitTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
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
              constraints: const BoxConstraints(maxWidth: 400),
              child: FadeTransition(
                opacity: _fade,
                child: SlideTransition(
                  position: _slide,
                  child: Semantics(
                    liveRegion: true,
                    child: Material(
                      type: MaterialType.transparency,
                      child: Ps5Panel(
                        key: const ValueKey('ps5-big-screen-toast'),
                        opaque: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 13,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.info_outline_rounded,
                              size: 18,
                              color: Ps5Colors.accent,
                            ),
                            const SizedBox(width: 12),
                            Flexible(
                              child: Text(
                                widget.message,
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
  final ps5 = usesPs5Chrome(context);
  final notifier = ValueNotifier(message);
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => Positioned.fill(
      child: Stack(
        children: [
          ModalBarrier(
            dismissible: false,
            color: ps5 ? const Color(0xA6000000) : const Color(0x55000000),
          ),
          Center(
            child: _ProgressCard(
              title: title,
              message: notifier,
              miuix: miuix,
              ps5: ps5,
            ),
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
    required this.ps5,
  });

  final String title;
  final ValueListenable<String> message;
  final bool miuix;
  final bool ps5;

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
            SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: ps5 ? Ps5Colors.accent : null,
              ),
            ),
          const SizedBox(width: 16),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: ps5 ? Ps5Colors.text : null,
                    decoration: ps5 ? TextDecoration.none : null,
                    fontSize: ps5 ? 16 : null,
                  ),
                ),
                const SizedBox(height: 5),
                ValueListenableBuilder<String>(
                  valueListenable: message,
                  builder: (context, value, _) => Text(
                    value,
                    style: ps5
                        ? const TextStyle(
                            color: Ps5Colors.textMuted,
                            decoration: TextDecoration.none,
                            fontSize: 13,
                            fontWeight: FontWeight.w400,
                          )
                        : null,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 360),
      child: ps5
          ? Material(
              type: MaterialType.transparency,
              child: Ps5Panel(opaque: true, child: content),
            )
          : miuix
          ? MiuixCard(child: content)
          : Card(child: content),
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
