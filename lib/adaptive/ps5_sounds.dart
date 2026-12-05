import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';

enum Ps5UiSound { tick, confirm, back }

/// PS5 壳的界面音效：切换选中 / 确认点击 / 返回上一级。
///
/// 用小池轮换播放器避免快速连续操作时互相截断。测试环境（无插件）下静音。
abstract final class Ps5UiSounds {
  static const _tickAsset = 'audio/ui_tick.wav';
  static const _confirmAsset = 'audio/ui_confirm.wav';
  static const _backAsset = 'audio/ui_back.wav';
  static const _bootAsset = 'audio/big_screen_boot.wav';

  static final List<AudioPlayer> _pool = List.generate(4, (_) => AudioPlayer());
  static final AudioPlayer _bootPlayer = AudioPlayer();
  static var _next = 0;

  static bool get _muted =>
      Platform.environment.containsKey('FLUTTER_TEST') ||
      Platform.environment.containsKey('INTEGRATION_TEST');

  /// 选中项移动 / 悬停切换。
  static void tick() => _play(_tickAsset, 0.32);

  /// 确认、点击、打开。
  static void confirm() => _play(_confirmAsset, 0.42);

  /// 取消、返回、关闭、退出。
  static void back() => _play(_backAsset, 0.4);

  /// 大屏幕启动开场音效（独立播放器，不被列表选择音效截断）。
  ///
  /// 在实际开始出声时完成，过场据此起步以对齐音画；加载过慢或失败时
  /// 不超过 [startTimeout] 即放行，避免过场被音频卡住。
  static Future<void> boot({
    Duration startTimeout = const Duration(milliseconds: 400),
  }) async {
    if (_muted) return;
    try {
      await _bootPlayer
          .play(AssetSource(_bootAsset), volume: 0.78)
          .timeout(startTimeout);
    } catch (_) {}
  }

  /// 退出大屏或过场未播完被销毁时停止开机音效。
  static void stopBoot() {
    if (_muted) return;
    unawaited(_bootPlayer.stop().catchError((_) {}));
  }

  static void play(Ps5UiSound sound) {
    switch (sound) {
      case Ps5UiSound.tick:
        tick();
      case Ps5UiSound.confirm:
        confirm();
      case Ps5UiSound.back:
        back();
    }
  }

  static void _play(String asset, double volume) {
    if (_muted) return;
    final player = _pool[_next % _pool.length];
    _next++;
    unawaited(
      player.play(AssetSource(asset), volume: volume).catchError((_) {}),
    );
  }
}

/// A dialog's initial focus is part of opening it; subsequent moves get a cue.
final class Ps5FocusSound {
  bool _hasFocused = false;

  void onChange(bool focused, {bool defaultFocus = false}) {
    if (!focused) return;
    if (!defaultFocus || _hasFocused) Ps5UiSounds.tick();
    _hasFocused = true;
  }
}
