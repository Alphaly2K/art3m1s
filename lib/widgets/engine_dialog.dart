import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../adaptive/ps5_chrome.dart';
import '../adaptive/ps5_sounds.dart';
import '../controllers/ps5_input.dart';
import '../engine/engine_runtime.dart';

Future<EngineDialogResult?> showEngineDialog(
  BuildContext context,
  EngineDialogRequest request,
) {
  final bigScreen = usesPs5Chrome(context);
  if (bigScreen) {
    return showGeneralDialog<EngineDialogResult>(
      context: context,
      barrierDismissible: request.hasCancel && request.choices.isEmpty,
      barrierLabel: '关闭',
      barrierColor: const Color(0xAA000000),
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (ctx, animation, secondaryAnimation) => PopScope(
        canPop: request.choices.isEmpty && request.hasCancel,
        child: _EngineDialog(request: request, bigScreen: true),
      ),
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
  return showDialog<EngineDialogResult>(
    context: context,
    barrierDismissible: request.hasCancel && request.choices.isEmpty,
    builder: (_) => PopScope(
      canPop: request.choices.isEmpty,
      child: _EngineDialog(request: request),
    ),
  );
}

class _EngineDialog extends StatefulWidget {
  const _EngineDialog({required this.request, this.bigScreen = false});

  final EngineDialogRequest request;
  final bool bigScreen;

  @override
  State<_EngineDialog> createState() => _EngineDialogState();
}

class _EngineDialogState extends State<_EngineDialog> {
  late final TextEditingController _controller;
  bool _completed = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.request.initialText);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _close(bool accepted, {int? choice}) {
    if (_completed) return;
    _completed = true;
    final result = EngineDialogResult(
      accepted: accepted,
      text: _controller.text,
      choice: choice,
    );
    FocusManager.instance.primaryFocus?.unfocus();
    Navigator.of(context).pop(result);
  }

  @override
  Widget build(BuildContext context) {
    final request = widget.request;
    final localizations = MaterialLocalizations.of(context);
    if (widget.bigScreen) {
      return _buildPs5Dialog(context, request, localizations);
    }
    return AlertDialog(
      title: request.title.isEmpty ? null : Text(request.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (request.message.isNotEmpty) Text(request.message),
          if (request.message.isNotEmpty && request.hasTextField)
            const SizedBox(height: 16),
          if (request.hasTextField)
            TextField(
              controller: _controller,
              autofocus: true,
              maxLines: 1,
              textInputAction: TextInputAction.done,
              inputFormatters: [
                if (request.textFieldSize case final limit?)
                  LengthLimitingTextInputFormatter(limit),
              ],
              onSubmitted: (_) => _close(true),
            ),
        ],
      ),
      actions: request.choices.isNotEmpty
          ? [
              for (final (index, choice) in request.choices.indexed)
                if (index == 0)
                  FilledButton(
                    onPressed: () => _close(true, choice: choice.value),
                    child: Text(choice.label),
                  )
                else
                  TextButton(
                    onPressed: () => _close(false, choice: choice.value),
                    child: Text(choice.label),
                  ),
            ]
          : [
              if (request.hasCancel)
                TextButton(
                  onPressed: () => _close(false),
                  child: Text(localizations.cancelButtonLabel),
                ),
              FilledButton(
                onPressed: () => _close(true),
                child: Text(localizations.okButtonLabel),
              ),
            ],
    );
  }

  Widget _buildPs5Dialog(
    BuildContext context,
    EngineDialogRequest request,
    MaterialLocalizations localizations,
  ) {
    final maxWidth = math.min(
      540.0,
      math.max(0.0, MediaQuery.sizeOf(context).width - 48),
    );
    return Focus(
      canRequestFocus: false,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            ps5InputAction(event.logicalKey) == Ps5InputAction.back) {
          if (request.hasCancel && request.choices.isEmpty) {
            Ps5UiSounds.back();
            _close(false);
          }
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
                padding: const EdgeInsets.fromLTRB(26, 24, 26, 22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (request.title.isNotEmpty) ...[
                      Text(
                        request.title,
                        style: const TextStyle(
                          color: Ps5Colors.text,
                          fontSize: 21,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (request.message.isNotEmpty)
                      Text(
                        request.message,
                        style: const TextStyle(
                          color: Ps5Colors.textMuted,
                          fontSize: 14,
                          height: 1.5,
                        ),
                      ),
                    if (request.message.isNotEmpty && request.hasTextField)
                      const SizedBox(height: 16),
                    if (request.hasTextField)
                      Ps5Field(
                        controller: _controller,
                        label: request.title.isEmpty ? '输入内容' : '文本输入',
                        hintText: '',
                        maxLength: request.textFieldSize,
                        autofocus: true,
                      ),
                    const SizedBox(height: 24),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 10,
                      runSpacing: 8,
                      children: request.choices.isNotEmpty
                          ? [
                              for (final (index, choice)
                                  in request.choices.indexed)
                                Ps5Button(
                                  primary: index == 0,
                                  autofocus: index == 0 && !request.hasTextField,
                                  sound: index == 0
                                      ? Ps5UiSound.confirm
                                      : Ps5UiSound.back,
                                  onPressed: () =>
                                      _close(index == 0, choice: choice.value),
                                  child: Text(choice.label),
                                ),
                            ]
                          : [
                              if (request.hasCancel)
                                Ps5Button(
                                  sound: Ps5UiSound.back,
                                  onPressed: () => _close(false),
                                  child: Text(localizations.cancelButtonLabel),
                                ),
                              Ps5Button(
                                primary: true,
                                autofocus: !request.hasTextField,
                                onPressed: () => _close(true),
                                child: Text(localizations.okButtonLabel),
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
