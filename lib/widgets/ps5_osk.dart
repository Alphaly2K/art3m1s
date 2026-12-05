import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../adaptive/ps5_chrome.dart';
import '../adaptive/ps5_sounds.dart';

/// 弹出 PS5 风格软键盘，返回输入文本；取消（Esc / 手柄 B / 取消键）返回 null。
Future<String?> showPs5OnScreenKeyboard(
  BuildContext context, {
  required String title,
  String initialValue = '',
  String? hintText,
  bool obscureText = false,
  TextInputType? keyboardType,
  int? maxLength,
}) {
  return showGeneralDialog<String>(
    context: context,
    barrierDismissible: false,
    barrierLabel: '关闭',
    barrierColor: const Color(0x99000000),
    transitionDuration: const Duration(milliseconds: 180),
    pageBuilder: (ctx, animation, secondaryAnimation) {
      return _Ps5OnScreenKeyboard(
        title: title,
        initialValue: initialValue,
        hintText: hintText,
        obscureText: obscureText,
        keyboardType: keyboardType,
        maxLength: maxLength,
      );
    },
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

const _activateShortcuts = <ShortcutActivator, Intent>{
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.gameButton8): ActivateIntent(),
};

class _Ps5OnScreenKeyboard extends StatefulWidget {
  const _Ps5OnScreenKeyboard({
    required this.title,
    required this.initialValue,
    this.hintText,
    this.obscureText = false,
    this.keyboardType,
    this.maxLength,
  });

  final String title;
  final String initialValue;
  final String? hintText;
  final bool obscureText;
  final TextInputType? keyboardType;
  final int? maxLength;

  @override
  State<_Ps5OnScreenKeyboard> createState() => _Ps5OnScreenKeyboardState();
}

class _Ps5OnScreenKeyboardState extends State<_Ps5OnScreenKeyboard> {
  static const _lettersTop = ['q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p'];
  static const _lettersMiddle = ['a', 's', 'd', 'f', 'g', 'h', 'j', 'k', 'l'];
  static const _lettersBottom = ['z', 'x', 'c', 'v', 'b', 'n', 'm'];
  static const _digits = ['1', '2', '3', '4', '5', '6', '7', '8', '9', '0'];
  static const _symbols = ['-', '_', '.', '@', '/', ':', ';', "'", '"'];

  late String _text = widget.initialValue;
  bool _uppercase = false;

  bool get _numbersOnly => widget.keyboardType == TextInputType.number;

  void _insert(String value) {
    if (value.isEmpty) return;
    var toInsert = value;
    final limit = widget.maxLength;
    if (limit != null) {
      final remaining = limit - _text.length;
      if (remaining <= 0) return;
      if (toInsert.length > remaining) {
        toInsert = toInsert.substring(0, remaining);
      }
    }
    Ps5UiSounds.confirm();
    setState(() => _text += toInsert);
  }

  void _backspace() {
    if (_text.isEmpty) return;
    Ps5UiSounds.confirm();
    setState(() => _text = _text.substring(0, _text.length - 1));
  }

  void _clear() {
    if (_text.isEmpty) return;
    Ps5UiSounds.confirm();
    setState(() => _text = '');
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text;
    if (!mounted || raw == null || raw.isEmpty) return;
    var sanitized = raw.replaceAll(RegExp(r'[\r\n]+'), '');
    if (_numbersOnly) {
      sanitized = sanitized.replaceAll(RegExp(r'[^0-9]'), '');
    }
    _insert(sanitized);
  }

  void _toggleCase() {
    Ps5UiSounds.confirm();
    setState(() => _uppercase = !_uppercase);
  }

  void _submit() {
    Ps5UiSounds.confirm();
    Navigator.of(context).pop(_text);
  }

  void _cancel() {
    Ps5UiSounds.back();
    Navigator.of(context).pop();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.gameButtonB ||
        key == LogicalKeyboardKey.gameButton9) {
      _cancel();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace) {
      _backspace();
      return KeyEventResult.handled;
    }
    final hardware = HardwareKeyboard.instance;
    if ((hardware.isControlPressed || hardware.isMetaPressed) &&
        !hardware.isAltPressed &&
        key == LogicalKeyboardKey.keyV) {
      unawaited(_pasteFromClipboard());
      return KeyEventResult.handled;
    }
    if (hardware.isControlPressed ||
        hardware.isMetaPressed ||
        hardware.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final character = event.character;
    if (character != null && character.isNotEmpty) {
      final code = character.codeUnitAt(0);
      if (_numbersOnly) {
        if (code >= 48 && code <= 57) {
          _insert(character);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      if (code >= 32 && code != 127) {
        _insert(character);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final display = widget.obscureText ? '•' * _text.length : _text;
    final size = MediaQuery.sizeOf(context);
    final maxWidth = math.min(
      _numbersOnly ? 420.0 : 720.0,
      math.max(0.0, size.width - 48),
    );
    return Focus(
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: SafeArea(
        child: Align(
          alignment: _numbersOnly
              ? Alignment.center
              : const Alignment(0, 0.45),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: maxWidth,
                maxHeight: math.max(0.0, size.height - 48),
              ),
              child: Ps5MenuPanel(
                width: maxWidth,
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Ps5Colors.menuMuted,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.6,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0x99101620),
                            borderRadius: BorderRadius.circular(1),
                          ),
                          child: Row(
                            children: [
                              if (display.isEmpty) ...[
                                const _BlinkingCursor(),
                                Expanded(
                                  child: Text(
                                    widget.hintText ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: Ps5Colors.textMuted.withValues(
                                        alpha: 0.6,
                                      ),
                                      fontSize: 17,
                                    ),
                                  ),
                                ),
                              ] else ...[
                                Flexible(
                                  child: Text(
                                    display,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Ps5Colors.text,
                                      fontSize: 17,
                                    ),
                                  ),
                                ),
                                const _BlinkingCursor(),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        ..._buildGrid(),
                      ],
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

  List<Widget> _buildGrid() {
    if (_numbersOnly) {
      return [
        _keyRow([
          _OskKey(label: '1', autofocus: true, onPressed: () => _insert('1')),
          _OskKey(label: '2', onPressed: () => _insert('2')),
          _OskKey(label: '3', onPressed: () => _insert('3')),
        ]),
        _keyRow([
          _OskKey(label: '4', onPressed: () => _insert('4')),
          _OskKey(label: '5', onPressed: () => _insert('5')),
          _OskKey(label: '6', onPressed: () => _insert('6')),
        ]),
        _keyRow([
          _OskKey(label: '7', onPressed: () => _insert('7')),
          _OskKey(label: '8', onPressed: () => _insert('8')),
          _OskKey(label: '9', onPressed: () => _insert('9')),
        ]),
        _keyRow([
          _OskKey(label: '清空', fontSize: 15, onPressed: _clear),
          _OskKey(label: '0', onPressed: () => _insert('0')),
          _OskKey(icon: Icons.backspace_outlined, onPressed: _backspace),
        ]),
        _keyRow([
          _OskKey(label: '取消', fontSize: 15, onPressed: _cancel),
          _OskKey(label: '完成', fontSize: 15, accent: true, onPressed: _submit),
        ]),
      ];
    }
    return [
      _keyRow([
        for (var i = 0; i < _lettersTop.length; i++)
          _letterKey(_lettersTop[i], autofocus: i == 0),
      ]),
      _keyRow([for (final char in _lettersMiddle) _letterKey(char)]),
      _keyRow([
        _OskKey(
          flex: 15,
          label: '⇧',
          accent: _uppercase,
          onPressed: _toggleCase,
        ),
        for (final char in _lettersBottom) _letterKey(char),
        _OskKey(
          flex: 15,
          icon: Icons.backspace_outlined,
          onPressed: _backspace,
        ),
      ]),
      _keyRow([
        for (var i = 0; i < _digits.length; i++)
          _OskKey(label: _digits[i], onPressed: () => _insert(_digits[i])),
      ]),
      _keyRow([
        for (final char in _symbols)
          _OskKey(label: char, onPressed: () => _insert(char)),
      ]),
      _keyRow([
        _OskKey(
          flex: 15,
          label: _uppercase ? 'ABC' : 'abc',
          fontSize: 15,
          onPressed: _toggleCase,
        ),
        _OskKey(
          flex: 35,
          label: '空格',
          fontSize: 15,
          onPressed: () => _insert(' '),
        ),
        _OskKey(flex: 14, label: '清空', fontSize: 15, onPressed: _clear),
        _OskKey(flex: 18, label: '取消', fontSize: 15, onPressed: _cancel),
        _OskKey(
          flex: 18,
          label: '完成',
          fontSize: 15,
          accent: true,
          onPressed: _submit,
        ),
      ]),
    ];
  }

  Widget _letterKey(String char, {bool autofocus = false}) {
    final label = _uppercase ? char.toUpperCase() : char;
    return _OskKey(
      label: label,
      autofocus: autofocus,
      onPressed: () => _insert(label),
    );
  }

  Widget _keyRow(List<Widget> keys) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: SizedBox(
        height: 48,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: keys,
        ),
      ),
    );
  }
}

class _OskKey extends StatefulWidget {
  const _OskKey({
    required this.onPressed,
    this.label,
    this.icon,
    this.flex = 10,
    this.fontSize = 17,
    this.accent = false,
    this.autofocus = false,
  });

  final VoidCallback onPressed;
  final String? label;
  final IconData? icon;
  final int flex;
  final double fontSize;
  final bool accent;
  final bool autofocus;

  @override
  State<_OskKey> createState() => _OskKeyState();
}

class _OskKeyState extends State<_OskKey> {
  final _focusSound = Ps5FocusSound();
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    final color = widget.accent ? Ps5Colors.accent : Ps5Colors.text;
    return Expanded(
      flex: widget.flex,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3),
        child: FocusableActionDetector(
          autofocus: widget.autofocus,
          onFocusChange: (value) {
            _focusSound.onChange(value, defaultFocus: widget.autofocus);
            setState(() => _focused = value);
          },
          mouseCursor: SystemMouseCursors.click,
          shortcuts: _activateShortcuts,
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                widget.onPressed();
                return null;
              },
            ),
          },
          child: MouseRegion(
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              onTap: widget.onPressed,
              child: Stack(
                children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    curve: Curves.easeOutCubic,
                    decoration: BoxDecoration(
                      color: active
                          ? Ps5Colors.menuHighlight
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                    child: Center(
                      child: widget.icon != null
                          ? Icon(widget.icon, size: 19, color: color)
                          : Text(
                              widget.label ?? '',
                              maxLines: 1,
                              style: TextStyle(
                                color: color,
                                fontSize: widget.fontSize,
                                fontWeight: FontWeight.w400,
                              ),
                            ),
                    ),
                  ),
                  Positioned.fill(
                    child: Ps5AnimatedFocusBorder(
                      active: active,
                      borderRadius: 2,
                      strokeWidth: 1.5,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BlinkingCursor extends StatefulWidget {
  const _BlinkingCursor();

  @override
  State<_BlinkingCursor> createState() => _BlinkingCursorState();
}

class _BlinkingCursorState extends State<_BlinkingCursor> {
  late final Timer _timer;
  bool _visible = true;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 530), (_) {
      if (mounted) setState(() => _visible = !_visible);
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: _visible ? 1 : 0,
      child: const Text(
        '_',
        style: TextStyle(color: Ps5Colors.accent, fontSize: 17),
      ),
    );
  }
}
