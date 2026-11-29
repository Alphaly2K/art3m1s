import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audioplayers/audioplayers.dart' as audio;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../services/logger.dart';
import '../../engine_runtime.dart';
import '../../shared/audio_decode_utils.dart';
import 'file_provider.dart';
import 'v2_sdk/artemis_flutter_session.dart';

part 'v2_media_host.dart';

typedef MediaFinishedCallback = void Function(String? id);
typedef MediaAssetReader = Uint8List? Function(String path);
typedef AudioToWavDecoder =
    Future<void> Function(Uint8List bytes, String outputPath);

/// Host-owned audio output and runtime video presentation adapter.
///
/// Video decoding and composition live in `art3m1s-core`; this class only
/// forwards legacy host video commands as completion failures. Audio playback
/// is host-owned and intentionally uses platform channels rather than FFI
/// callback trampolines.
class MediaBridge implements EngineMediaHost {
  MediaBridge({
    required MediaFinishedCallback onVideoFinished,
    required MediaFinishedCallback onSoundFinished,
    bool? decodeCompressedAudio,
    this.audioDecoder = decodeAudioToPcmWavFile,
  }) : _videoFinishedCallback = onVideoFinished,
       _soundFinishedCallback = onSoundFinished,
       _decodeCompressedAudio =
           decodeCompressedAudio ?? (Platform.isMacOS || Platform.isIOS);

  final MediaFinishedCallback _videoFinishedCallback;
  final MediaFinishedCallback _soundFinishedCallback;
  final bool _decodeCompressedAudio;
  final AudioToWavDecoder audioDecoder;

  @override
  final ValueNotifier<EngineVideoPlayback?> videoPlayback =
      ValueNotifier<EngineVideoPlayback?>(null);

  @override
  final ValueNotifier<bool> fullscreenVideoBlocking = ValueNotifier<bool>(
    false,
  );

  final Map<String, double> _channelVolumes = {
    'master': 1,
    'bgm': 1,
    'se': 1,
    'voice': 1,
    'video': 1,
  };
  final Map<String, _AudioHandle> _sounds = {};
  final MediaOperationGate _audioOperations = MediaOperationGate();
  final Map<String, File> _assetCache = {};
  final Map<String, Future<File>> _audioDecodeTasks = {};
  final Directory _cacheDir = Directory.systemTemp.createTempSync(
    'art3m1s_media_',
  );
  Directory get _projectCacheDir => Directory('${_cacheDir.path}/project');

  _AudioHandle? _bgm;
  _AudioHandle? _videoAudio;
  MediaAssetReader? _assetReader;
  final Map<int, Uint8List> _engineEncoded = {};
  final Map<int, _AudioHandle> _engineHandles = {};
  bool _suspended = false;
  bool _disposed = false;

  @override
  bool get isFullscreenVideoBlocking => false;

  /// 常驻会话下 host 侧不能依赖进程级 [FileProvider] 索引；每个 runtime
  /// 注入自己的项目资源读取器，MediaBridge 才能稳定读取 BGM/SE/语音。
  void configureAssetReader(MediaAssetReader? reader) {
    _assetReader = reader;
  }

  @override
  Future<void> setSuspended(bool suspended) async {
    if (_disposed || _suspended == suspended) return;
    _suspended = suspended;
    final handles = <_AudioHandle>{
      ?_bgm,
      ?_videoAudio,
      ..._sounds.values,
      ..._engineHandles.values,
    };
    for (final handle in handles) {
      await handle.setHostSuspended(suspended);
    }
  }

  @override
  void handleEngineAudioCommand(EngineAudioCommand command) {
    if (_disposed) return;
    unawaited(_handleEngineAudioCommand(command));
  }

  void handleCommand(String kind, Map<String, dynamic> payload) {
    if (_disposed) return;
    unawaited(_handleCommand(kind, payload));
  }

  Future<File?> resolveAssetForTest(Map<String, dynamic> payload) {
    return _resolveAsset(payload);
  }

  Future<void> _handleCommand(String kind, Map<String, dynamic> payload) async {
    try {
      switch (kind) {
        case 'audio_set_volume':
          await _setVolume(payload);
        case 'audio_bgm_play':
          await _playBgm(payload, fadeMs: _int(payload['fade_ms']));
        case 'audio_bgm_crossfade':
          await _crossfadeBgm(payload, durationMs: _int(payload['time_ms']));
        case 'audio_bgm_stop':
          await _stopBgm(fadeMs: _int(payload['fade_ms']));
        case 'audio_bgm_fade':
          await _fadeBgm(payload);
        case 'audio_bgm_pan':
          await _panBgm(payload);
        case 'audio_se_play':
          await _playSound(payload, channel: 'se');
        case 'audio_se_stop':
          await _stopSound(
            _string(payload['id']),
            fadeMs: _int(payload['fade_ms']),
          );
        case 'audio_se_fade':
          await _fadeSound(_string(payload['id']), payload, channel: 'se');
        case 'audio_se_pan':
          await _panSound(_string(payload['id']), payload, channel: 'se');
        case 'audio_voice_play':
          await _playSound(payload, channel: 'voice');
        case 'audio_stop_all':
          await _stopAllAudio();
        case 'video_audio_play':
          await _playVideoAudio(payload);
        case 'video_play':
          _failHostVideoCommand(payload);
        case 'video_stop_all':
          await _stopVideoAudio();
        default:
          Log.debug('[MediaBridge] 未处理媒体命令: $kind');
      }
    } catch (e, st) {
      Log.error('[MediaBridge] $kind 处理失败: $e\n$st');
      _finishFailedCommand(kind, payload);
    }
  }

  Future<void> _handleEngineAudioCommand(EngineAudioCommand command) async {
    final streamId = command.streamId;
    final channel = command.channel;
    final operationKey = 'engine:$streamId';

    switch (command.kind) {
      case EngineAudioCommandKind.loadEncoded:
        _audioOperations.invalidate(operationKey);
        _engineEncoded[streamId] = command.payload;
        final old = _engineHandles.remove(streamId);
        if (old != null) await old.dispose();
      case EngineAudioCommandKind.createStream:
      case EngineAudioCommandKind.submitI16:
      case EngineAudioCommandKind.submitF32:
        Log.warn('[MediaBridge] PCM stream $streamId 尚未接入 Host 混音');
      case EngineAudioCommandKind.play:
        final ticket = _audioOperations.begin(operationKey);
        final bytes = _engineEncoded[streamId];
        if (bytes == null) {
          Log.warn('[MediaBridge] stream $streamId 尚未加载，忽略播放');
          return;
        }
        final old = _engineHandles.remove(streamId);
        if (old != null) await old.dispose();
        final playableFile = await _decodeBytesIfNeeded(
          bytes,
          cacheKey: 'engine:$streamId:${_stableBytesId(bytes)}',
        );
        if (!_isCurrentAudioOperation(ticket)) return;
        _AudioHandle? handle;
        final created = await _AudioHandle.create(
          id: command.id,
          file: playableFile,
          bytes: playableFile == null ? bytes : null,
          loopFile: null,
          channel: channel,
          gain: command.volume,
          pan: command.pan,
          loop: command.repeat,
          onCompleted: (_) {
            if (identical(_engineHandles[streamId], handle)) {
              _engineHandles.remove(streamId);
            }
          },
        );
        handle = created;
        if (!_isCurrentAudioOperation(ticket)) {
          await created.dispose();
          return;
        }
        _engineHandles[streamId] = handle;
        await handle.setHostSuspended(_suspended);
        await handle.setEffectiveVolume(
          command.fadeMs > 0 ? 0 : _effectiveVolume(channel, handle.gain),
        );
        await handle.play();
        if (command.fadeMs > 0) {
          await handle.fadeTo(
            _effectiveVolume(channel, handle.gain),
            command.fadeMs,
          );
        }
      case EngineAudioCommandKind.stop:
        _audioOperations.invalidate(operationKey);
        final handle = _engineHandles.remove(streamId);
        if (handle == null) return;
        if (command.fadeMs > 0) await handle.fadeTo(0, command.fadeMs);
        await handle.dispose();
      case EngineAudioCommandKind.pause:
        await _engineHandles[streamId]?.pause();
      case EngineAudioCommandKind.resume:
        await _engineHandles[streamId]?.play();
      case EngineAudioCommandKind.setParams:
        final handle = _engineHandles[streamId];
        if (handle == null) return;
        handle.gain = command.volume;
        await handle.setEffectiveVolume(
          _effectiveVolume(channel, command.volume),
        );
        await handle.setPan(command.pan);
      case EngineAudioCommandKind.destroyStream:
        _audioOperations.invalidate(operationKey);
        _engineEncoded.remove(streamId);
        final handle = _engineHandles.remove(streamId);
        if (handle != null) await handle.dispose();
      case EngineAudioCommandKind.masterVolume:
        _channelVolumes['master'] = command.volume.clamp(0, 1);
        final handles = <_AudioHandle>[
          ?_bgm,
          ..._sounds.values,
          ..._engineHandles.values,
        ];
        for (final handle in handles) {
          await handle.setEffectiveVolume(
            _effectiveVolume(handle.channel, handle.gain),
          );
        }
    }
  }

  void _failHostVideoCommand(Map<String, dynamic> payload) {
    final id = _string(payload['id']);
    Log.warn(
      '[MediaBridge] 当前 core 未启用 runtime 视频解码，宿主视频后端已移除，'
      '跳过视频命令: id=${id ?? "fullscreen"}',
    );
    _videoFinishedCallback(id);
  }

  Future<void> _setVolume(Map<String, dynamic> payload) async {
    final channel = _string(payload['channel']);
    if (channel == null) return;
    _channelVolumes[channel] = _double(payload['value'], 1).clamp(0, 1);
    final bgm = _bgm;
    if (bgm != null) {
      await bgm.setEffectiveVolume(_effectiveVolume('bgm', bgm.gain));
    }
    for (final sound in _sounds.values.toList()) {
      await sound.setEffectiveVolume(
        _effectiveVolume(sound.channel, sound.gain),
      );
    }
    final videoAudio = _videoAudio;
    if (videoAudio != null) {
      await videoAudio.setEffectiveVolume(
        _effectiveVolume('video', videoAudio.gain),
      );
    }
  }

  Future<void> _playVideoAudio(Map<String, dynamic> payload) async {
    final path = _string(payload['path']);
    if (path == null) return;
    final ticket = _audioOperations.begin(_videoAudioOperationKey);
    Uint8List bytes;
    try {
      final file = File(path);
      bytes = await file.readAsBytes();
      try {
        await file.delete();
      } catch (_) {}
    } catch (error) {
      Log.warn('[MediaBridge] 视频音轨读取失败: $path: $error');
      return;
    }
    if (!_isCurrentAudioOperation(ticket)) return;

    final previous = _videoAudio;
    _videoAudio = null;
    if (previous != null) await previous.dispose();
    if (!_isCurrentAudioOperation(ticket)) return;

    final playableFile = await _decodeBytesIfNeeded(
      bytes,
      cacheKey: 'video:${_stableBytesId(bytes)}',
    );
    if (!_isCurrentAudioOperation(ticket)) return;

    _AudioHandle? handle;
    final created = await _AudioHandle.create(
      id: _string(payload['id']),
      file: playableFile,
      bytes: playableFile == null ? bytes : null,
      loopFile: null,
      channel: 'video',
      gain: 1,
      pan: 0,
      loop: _bool(payload['loop']),
      onCompleted: (_) {
        if (identical(_videoAudio, handle)) {
          _videoAudio = null;
          if (handle != null) unawaited(handle.dispose());
        }
      },
    );
    handle = created;
    if (!_isCurrentAudioOperation(ticket)) {
      await created.dispose();
      return;
    }
    _videoAudio = created;
    await created.setHostSuspended(_suspended);
    await created.setEffectiveVolume(_effectiveVolume('video', 1));
    await created.play();
  }

  Future<void> _stopVideoAudio() async {
    _audioOperations.invalidate(_videoAudioOperationKey);
    final handle = _videoAudio;
    _videoAudio = null;
    if (handle != null) await handle.dispose();
  }

  Future<void> _playBgm(
    Map<String, dynamic> payload, {
    required int fadeMs,
  }) async {
    final ticket = _audioOperations.begin(_bgmOperationKey);
    try {
      final file = await _resolveAsset(payload);
      if (!_isCurrentAudioOperation(ticket)) return;
      if (file == null) {
        _soundFinishedCallback(null);
        return;
      }

      final loopFile = await _resolveAsset(
        payload,
        fileKey: 'loop_file',
        resolvedFileKey: 'resolved_loop_file',
      );
      if (!_isCurrentAudioOperation(ticket)) return;

      final previous = _bgm;
      _bgm = null;
      if (previous != null) await previous.dispose();
      if (!_isCurrentAudioOperation(ticket)) return;

      final gain = _gain(payload['gain']);
      _AudioHandle? handle;
      final created = await _AudioHandle.create(
        id: null,
        file: file,
        loopFile: loopFile,
        channel: 'bgm',
        gain: gain,
        pan: _pan(payload['pan']),
        loop: _bool(payload['loop']),
        onCompleted: (_) {
          final completed = handle;
          if (completed == null) return;
          if (!_isCurrentAudioOperation(ticket) ||
              !identical(_bgm, completed)) {
            unawaited(completed.dispose());
            return;
          }
          _bgm = null;
          unawaited(completed.dispose());
          _soundFinishedCallback(null);
        },
      );
      handle = created;
      if (!_isCurrentAudioOperation(ticket)) {
        await created.dispose();
        return;
      }

      _bgm = created;
      await created.setHostSuspended(_suspended);
      await created.setEffectiveVolume(
        fadeMs > 0 ? 0 : _effectiveVolume('bgm', gain),
      );
      if (!_isCurrentAudioOperation(ticket) || !identical(_bgm, created)) {
        return;
      }
      await created.play();
      if (fadeMs > 0 && _isCurrentAudioOperation(ticket)) {
        await created.fadeTo(_effectiveVolume('bgm', gain), fadeMs);
      }
    } catch (_) {
      if (!_isCurrentAudioOperation(ticket)) return;
      rethrow;
    }
  }

  Future<void> _crossfadeBgm(
    Map<String, dynamic> payload, {
    required int durationMs,
  }) async {
    final ticket = _audioOperations.begin(_bgmOperationKey);
    _AudioHandle? created;
    try {
      final file = await _resolveAsset(payload);
      if (!_isCurrentAudioOperation(ticket)) return;
      if (file == null) {
        _soundFinishedCallback(null);
        return;
      }

      final loopFile = await _resolveAsset(
        payload,
        fileKey: 'loop_file',
        resolvedFileKey: 'resolved_loop_file',
      );
      if (!_isCurrentAudioOperation(ticket)) return;

      final gain = _gain(payload['gain']);
      _AudioHandle? callbackHandle;
      created = await _AudioHandle.create(
        id: null,
        file: file,
        loopFile: loopFile,
        channel: 'bgm',
        gain: gain,
        pan: _pan(payload['pan']),
        loop: _bool(payload['loop']),
        onCompleted: (_) {
          final completed = callbackHandle;
          if (completed == null) return;
          if (!_isCurrentAudioOperation(ticket) ||
              !identical(_bgm, completed)) {
            unawaited(completed.dispose());
            return;
          }
          _bgm = null;
          unawaited(completed.dispose());
          _soundFinishedCallback(null);
        },
      );
      callbackHandle = created;
      if (!_isCurrentAudioOperation(ticket)) {
        await created.dispose();
        return;
      }

      final previous = _bgm;
      _bgm = created;
      await created.setHostSuspended(_suspended);
      await created.setEffectiveVolume(
        durationMs > 0 ? 0 : _effectiveVolume('bgm', gain),
      );
      if (!_isCurrentAudioOperation(ticket) || !identical(_bgm, created)) {
        return;
      }
      await created.play();

      if (durationMs > 0) {
        await Future.wait([
          created.fadeTo(_effectiveVolume('bgm', gain), durationMs),
          if (previous != null) previous.fadeTo(0, durationMs),
        ]);
      }
      if (previous != null) await previous.dispose();
    } catch (_) {
      if (created != null && !identical(_bgm, created)) {
        await created.dispose();
      }
      if (!_isCurrentAudioOperation(ticket)) return;
      rethrow;
    }
  }

  Future<void> _stopBgm({required int fadeMs}) async {
    _audioOperations.invalidate(_bgmOperationKey);
    final bgm = _bgm;
    _bgm = null;
    if (bgm == null) return;
    if (fadeMs > 0) await bgm.fadeTo(0, fadeMs);
    await bgm.dispose();
  }

  Future<void> _fadeBgm(Map<String, dynamic> payload) async {
    final bgm = _bgm;
    if (bgm == null) return;
    bgm.gain = _gain(payload['gain'], fallback: bgm.gain);
    await bgm.fadeTo(
      _effectiveVolume('bgm', bgm.gain),
      _int(payload['time_ms']),
    );
  }

  Future<void> _panBgm(Map<String, dynamic> payload) async {
    final bgm = _bgm;
    if (bgm == null) return;
    await bgm.panTo(_pan(payload['pan']), _int(payload['time_ms']));
  }

  Future<void> _playSound(
    Map<String, dynamic> payload, {
    required String channel,
  }) async {
    final id = _string(payload['id']) ?? '';
    final key = _soundKey(channel, id);
    final ticket = _audioOperations.begin(key);
    try {
      final file = await _resolveAsset(payload);
      if (!_isCurrentAudioOperation(ticket)) return;
      if (file == null) {
        _soundFinishedCallback(id);
        return;
      }

      final previous = _sounds.remove(key);
      if (previous != null) await previous.dispose();
      if (!_isCurrentAudioOperation(ticket)) return;

      final gain = _gain(payload['gain']);
      _AudioHandle? handle;
      final created = await _AudioHandle.create(
        id: id,
        file: file,
        loopFile: null,
        channel: channel,
        gain: gain,
        pan: _pan(payload['pan']),
        loop: _bool(payload['loop']),
        onCompleted: (finishedId) {
          final completed = handle;
          if (completed == null) return;
          if (!_isCurrentAudioOperation(ticket) ||
              !identical(_sounds[key], completed)) {
            unawaited(completed.dispose());
            return;
          }
          _sounds.remove(key);
          unawaited(completed.dispose());
          _soundFinishedCallback(finishedId);
        },
      );
      handle = created;
      if (!_isCurrentAudioOperation(ticket)) {
        await created.dispose();
        return;
      }

      _sounds[key] = created;
      await created.setHostSuspended(_suspended);
      final fadeMs = _int(payload['fade_ms']);
      await created.setEffectiveVolume(
        fadeMs > 0 ? 0 : _effectiveVolume(channel, gain),
      );
      if (!_isCurrentAudioOperation(ticket) ||
          !identical(_sounds[key], created)) {
        return;
      }
      await created.play();
      if (fadeMs > 0 && _isCurrentAudioOperation(ticket)) {
        await created.fadeTo(_effectiveVolume(channel, gain), fadeMs);
      }
    } catch (_) {
      if (!_isCurrentAudioOperation(ticket)) return;
      rethrow;
    }
  }

  Future<void> _stopSound(String? id, {required int fadeMs}) async {
    if (id == null) return;
    final keys = {_soundKey('se', id), _soundKey('voice', id)};
    for (final key in keys) {
      _audioOperations.invalidate(key);
    }
    final handles = <_AudioHandle>[];
    for (final key in keys) {
      final handle = _sounds.remove(key);
      if (handle != null) handles.add(handle);
    }
    for (final handle in handles) {
      if (fadeMs > 0) await handle.fadeTo(0, fadeMs);
      await handle.dispose();
    }
  }

  Future<void> _fadeSound(
    String? id,
    Map<String, dynamic> payload, {
    required String channel,
  }) async {
    if (id == null) return;
    final handle = _controlledSound(id, preferredChannel: channel);
    if (handle == null) return;
    handle.gain = _gain(payload['gain'], fallback: handle.gain);
    await handle.fadeTo(
      _effectiveVolume(channel, handle.gain),
      _int(payload['time_ms']),
    );
  }

  Future<void> _panSound(
    String? id,
    Map<String, dynamic> payload, {
    required String channel,
  }) async {
    if (id == null) return;
    final handle = _controlledSound(id, preferredChannel: channel);
    if (handle == null) return;
    await handle.panTo(_pan(payload['pan']), _int(payload['time_ms']));
  }

  Future<void> _stopAllAudio() async {
    _audioOperations.invalidateAll();
    final bgm = _bgm;
    _bgm = null;
    final videoAudio = _videoAudio;
    _videoAudio = null;
    final handles = _sounds.values.toList();
    _sounds.clear();
    final engineHandles = _engineHandles.values.toList();
    _engineHandles.clear();
    _engineEncoded.clear();
    if (bgm != null) await bgm.dispose();
    if (videoAudio != null) await videoAudio.dispose();
    for (final handle in handles) {
      await handle.dispose();
    }
    for (final handle in engineHandles) {
      await handle.dispose();
    }
  }

  bool _isCurrentAudioOperation(MediaOperationTicket ticket) {
    return !_disposed && _audioOperations.isCurrent(ticket);
  }

  _AudioHandle? _controlledSound(
    String id, {
    required String preferredChannel,
  }) {
    final preferred = _sounds[_soundKey(preferredChannel, id)];
    if (preferred != null) return preferred;
    return _sounds[_soundKey(preferredChannel == 'voice' ? 'se' : 'voice', id)];
  }

  @override
  Future<void> skipVideo() async {
    // Runtime video is submitted as part of the normal core frame. A host
    // skip button is therefore only a completion notification.
    await _stopVideoAudio();
    _videoFinishedCallback(null);
  }

  Future<File?> _resolveAsset(
    Map<String, dynamic> payload, {
    String fileKey = 'file',
    String resolvedFileKey = 'resolved_file',
    bool projectOnly = false,
  }) async {
    final path = _string(payload[fileKey]);
    final resolved = _string(payload[resolvedFileKey]);
    final candidates = <String>[
      if (resolved != null && resolved.isNotEmpty) resolved,
      if (path != null && path.isNotEmpty && path != resolved) path,
    ];
    if (candidates.isEmpty) return null;

    for (final candidate in _expandCandidates(candidates)) {
      final cached = _assetCache[candidate];
      if (cached != null && cached.existsSync()) return cached;
      final bytes =
          _assetReader?.call(candidate) ??
          (projectOnly ? null : FileProvider.readFile(candidate));
      if (bytes == null) continue;
      final directory = projectOnly ? _projectCacheDir : _cacheDir;
      if (projectOnly) await directory.create(recursive: true);
      final decoded = await _decodeBytesIfNeeded(
        bytes,
        cacheKey: 'asset:$candidate',
        directory: directory,
      );
      if (decoded != null) {
        _assetCache[candidate] = decoded;
        return decoded;
      }
      final file = File(
        '${directory.path}${Platform.pathSeparator}'
        '${_stableId(candidate)}${_extension(candidate)}',
      );
      file.writeAsBytesSync(bytes, flush: true);
      _assetCache[candidate] = file;
      return file;
    }

    Log.warn('[MediaBridge] 媒体资源不存在: ${candidates.join(' -> ')}');
    return null;
  }

  Future<File?> _decodeBytesIfNeeded(
    Uint8List bytes, {
    required String cacheKey,
    Directory? directory,
  }) async {
    if (!_decodeCompressedAudio || !encodedAudioNeedsPcmWav(bytes)) {
      return null;
    }
    final internalKey = '@decoded:$cacheKey';
    final cached = _assetCache[internalKey];
    if (cached != null && cached.existsSync()) return cached;

    final task = _audioDecodeTasks.putIfAbsent(internalKey, () async {
      final output = File(
        '${(directory ?? _cacheDir).path}${Platform.pathSeparator}'
        'decoded_${_stableId(cacheKey)}.wav',
      );
      final stopwatch = Stopwatch()..start();
      try {
        await audioDecoder(bytes, output.path);
      } catch (_) {
        try {
          if (output.existsSync()) output.deleteSync();
        } catch (_) {}
        rethrow;
      }
      stopwatch.stop();
      Log.debug(
        '[MediaBridge] 已将压缩音频转换为 PCM WAV '
        '(${bytes.length} bytes, ${stopwatch.elapsedMilliseconds} ms): '
        '${output.path}',
      );
      return output;
    });
    try {
      final output = await task;
      _assetCache[internalKey] = output;
      return output;
    } finally {
      if (identical(_audioDecodeTasks[internalKey], task)) {
        _audioDecodeTasks.remove(internalKey);
      }
    }
  }

  Iterable<String> _expandCandidates(List<String> paths) sync* {
    final seen = <String>{};
    for (final path in paths) {
      final normalized = path.replaceAll('\\', '/');
      for (final candidate in [
        normalized,
        if (!_hasExtension(normalized)) '$normalized.ogg',
        if (!_hasExtension(normalized)) '$normalized.oga',
        if (!_hasExtension(normalized)) '$normalized.wav',
        if (!_hasExtension(normalized)) '$normalized.mp3',
        if (!_hasExtension(normalized)) '$normalized.m4a',
      ]) {
        if (seen.add(candidate)) yield candidate;
      }
    }
  }

  bool _hasExtension(String path) {
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    return dot > 0 && dot < name.length - 1;
  }

  double _effectiveVolume(String channel, double gain) {
    final master = _channelVolumes['master'] ?? 1;
    final channelVolume = _channelVolumes[channel] ?? 1;
    return (master * channelVolume * gain).clamp(0, 1);
  }

  void _finishFailedCommand(String kind, Map<String, dynamic> payload) {
    if (kind == 'video_play') {
      _videoFinishedCallback(_string(payload['id']));
    } else if (kind == 'audio_bgm_play' || kind == 'audio_bgm_crossfade') {
      _soundFinishedCallback(null);
    } else if (kind == 'audio_se_play') {
      _soundFinishedCallback(_string(payload['id']));
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _stopAllAudio();
    for (final task in _audioDecodeTasks.values.toList()) {
      try {
        await task;
      } catch (_) {}
    }
    _audioDecodeTasks.clear();
    videoPlayback.dispose();
    fullscreenVideoBlocking.dispose();
    try {
      if (_cacheDir.existsSync()) _cacheDir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

typedef VideoPlayback = EngineVideoPlayback;

class _AudioHandle {
  _AudioHandle({
    required this.id,
    required this.player,
    required this.loopPlayer,
    this.nativeLoop,
    required this.channel,
    required this.loop,
    required this.loopFile,
    required this.gain,
    required this.pan,
    required this.onCompleted,
    required this.onFailed,
    required this.suspendWithSession,
  });

  final String? id;
  static const _bgmChannel = MethodChannel('art3m1s/gapless_bgm');

  final audio.AudioPlayer? player;
  final int? nativeLoop;

  Future<void> _native(String method, [double? value]) => _bgmChannel
      .invokeMethod<void>(method, {'id': nativeLoop, 'value': ?value});

  Future<void> _resumePrimary() =>
      nativeLoop != null ? _native('play') : player!.resume();

  Future<void> _pausePrimary() =>
      nativeLoop != null ? _native('pause') : player!.pause();
  final audio.AudioPlayer? loopPlayer;
  final String channel;
  final bool loop;
  final File? loopFile;
  final void Function(String? id) onCompleted;
  final void Function()? onFailed;
  final bool suspendWithSession;
  double gain;
  double pan;
  _AudioRamp? _fade;
  _AudioRamp? _pan;
  Future<void>? _playbackChange;
  Future<void>? _hostSuspensionChange;
  StreamSubscription<void>? _completionSubscription;
  StreamSubscription<audio.AudioEvent>? _loopSubscription;
  bool _completed = false;
  bool _loopSegmentStarted = false;
  bool _hostSuspended = false;
  bool _primaryRequested = false;
  bool _loopRequested = false;
  bool _resumePrimaryAfterSuspend = false;
  bool _resumeLoopAfterSuspend = false;
  bool _disposed = false;
  double _effectiveVolume = 1;
  double _volumeScale = 1;

  bool get canReportStarted => !_hostSuspended && _hostSuspensionChange == null;

  static Future<_AudioHandle> create({
    required String? id,
    required File? file,
    Uint8List? bytes,
    required File? loopFile,
    required String channel,
    required double gain,
    required double pan,
    required bool loop,
    required void Function(String? id) onCompleted,
    void Function()? onFailed,
    bool suspendWithSession = false,
  }) async {
    assert(file != null || bytes != null);
    if (loop && loopFile != null && file != null && Platform.isMacOS) {
      final nativeLoop = await _bgmChannel.invokeMethod<int>('open', {
        'intro': file.path,
        'loop': loopFile.path,
      });
      if (nativeLoop == null) throw StateError('Missing native BGM handle');
      final handle = _AudioHandle(
        id: id,
        player: null,
        loopPlayer: null,
        nativeLoop: nativeLoop,
        channel: channel,
        loop: true,
        loopFile: loopFile,
        gain: gain,
        pan: pan,
        onCompleted: onCompleted,
        onFailed: onFailed,
        suspendWithSession: suspendWithSession,
      );
      try {
        await handle.setPan(pan);
        return handle;
      } catch (_) {
        await handle.dispose();
        rethrow;
      }
    }
    final player = audio.AudioPlayer();
    final loopPlayer = loopFile == null ? null : audio.AudioPlayer();
    final handle = _AudioHandle(
      id: id,
      player: player,
      loopPlayer: loopPlayer,
      channel: channel,
      loop: loop,
      loopFile: loopFile,
      gain: gain,
      pan: pan,
      onCompleted: onCompleted,
      onFailed: onFailed,
      suspendWithSession: suspendWithSession,
    );
    void onError(Object _) => handle._complete(failed: true);
    void onPrimaryError(Object error) {
      if (!handle._loopSegmentStarted) onError(error);
    }

    handle._completionSubscription = player.onPlayerComplete.listen(
      (_) => unawaited(handle._handleCompletion()),
      onError: onFailed == null ? null : onPrimaryError,
    );
    if (onFailed != null) {
      handle._loopSubscription = loopPlayer?.eventStream.listen(
        null,
        onError: onError,
      );
    }
    try {
      if (loopPlayer != null) {
        // Prepare the B segment on its own player before A starts. Advancing
        // only this preloaded player when A completes avoids the source-open
        // and buffering gap caused by reusing the completed A player.
        await loopPlayer.setReleaseMode(audio.ReleaseMode.loop);
        await loopPlayer.setSource(audio.DeviceFileSource(loopFile!.path));
      }
      await player.setReleaseMode(
        loop && loopFile == null
            ? audio.ReleaseMode.loop
            : audio.ReleaseMode.stop,
      );
      await player.setSource(
        bytes != null
            ? audio.BytesSource(bytes)
            : audio.DeviceFileSource(file!.path),
      );
      await handle.setPan(pan);
      return handle;
    } catch (_) {
      await handle.dispose();
      rethrow;
    }
  }

  Future<void> _handleCompletion() async {
    if (_disposed || _completed || _loopSegmentStarted) return;
    if (loop && loopFile == null) return;
    _primaryRequested = false;
    _resumePrimaryAfterSuspend = false;
    if (loop) {
      final next = loopFile;
      if (next == null) return;
      _loopSegmentStarted = true;
      try {
        final nextPlayer = loopPlayer;
        if (nextPlayer == null) {
          _complete(failed: true);
          return;
        }
        await _changePlayback(() async {
          _loopRequested = true;
          if (_hostSuspended) {
            _resumeLoopAfterSuspend = true;
          } else {
            await nextPlayer.resume();
          }
        });
        Log.debug('[MediaBridge] BGM 已进入 B 段循环: ${next.path}');
      } catch (error, stackTrace) {
        Log.warn(
          '[MediaBridge] BGM B 段播放失败: ${next.path}: '
          '$error\n$stackTrace',
        );
        _complete(failed: true);
      }
      return;
    }
    _complete();
  }

  void _complete({bool failed = false}) {
    if (_disposed || _completed) return;
    _completed = true;
    if (failed && onFailed != null) {
      onFailed!();
    } else {
      onCompleted(id);
    }
  }

  Future<void> play() => _changePlayback(() async {
    if (_disposed) return;
    _primaryRequested = true;
    if (_hostSuspended) {
      _resumePrimaryAfterSuspend = true;
      return;
    }
    await _resumePrimary();
  });

  Future<void> pause() async {
    _primaryRequested = false;
    _resumePrimaryAfterSuspend = false;
    if (!_disposed) await _pausePrimary();
  }

  Future<void> setHostSuspended(bool suspended) async {
    if (_disposed) return;
    if (_hostSuspended == suspended) {
      await _hostSuspensionChange;
      return;
    }
    _hostSuspended = suspended;
    if (suspendWithSession) {
      if (suspended) {
        _fade?.pause();
        _pan?.pause();
      } else {
        _fade?.resume();
        _pan?.resume();
      }
    }
    final change = _hostSuspensionChange = _changePlayback(
      () => _setPlayersSuspended(suspended),
    );
    try {
      await change;
    } finally {
      if (identical(_hostSuspensionChange, change)) {
        _hostSuspensionChange = null;
      }
    }
  }

  Future<void> _changePlayback(Future<void> Function() operation) {
    if (!suspendWithSession) return operation();

    Future<void> run() async {
      if (!_disposed) await operation();
    }

    // AudioPlayer updates its state after the native reply.
    final previous = _playbackChange;
    final result = previous == null ? run() : previous.then((_) => run());
    _playbackChange = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _setPlayersSuspended(bool suspended) async {
    if (suspended) {
      final nextPlayer = loopPlayer;
      // A native player can emit onComplete and then loop on its own.
      final pausePrimary = suspendWithSession || nativeLoop != null
          ? _primaryRequested
          : player?.state == audio.PlayerState.playing;
      final pauseLoop = suspendWithSession
          ? _loopRequested
          : nextPlayer?.state == audio.PlayerState.playing;
      _resumePrimaryAfterSuspend |= pausePrimary;
      _resumeLoopAfterSuspend |= pauseLoop;
      await Future.wait([
        if (pausePrimary) _pausePrimary(),
        if (pauseLoop && nextPlayer != null) nextPlayer.pause(),
      ]);
      return;
    }
    final resumePrimary = _resumePrimaryAfterSuspend;
    final resumeLoop = _resumeLoopAfterSuspend;
    _resumePrimaryAfterSuspend = false;
    _resumeLoopAfterSuspend = false;
    await Future.wait([
      if (resumePrimary && !_completed) _resumePrimary(),
      if (resumeLoop && !_completed && loopPlayer != null) loopPlayer!.resume(),
    ]);
  }

  Future<void> setEffectiveVolume(double volume) async {
    _effectiveVolume = math.max(0.0, volume);
    await _applyVolume();
  }

  Future<void> setVolumeScale(double scale) async {
    _volumeScale = scale;
    await _applyVolume();
  }

  Future<void> _applyVolume() async {
    if (_disposed) return;
    final volume = (_effectiveVolume * _volumeScale).clamp(0.0, 1.0);
    await Future.wait([
      if (nativeLoop != null) _native('volume', volume),
      if (player != null) player!.setVolume(volume),
      if (loopPlayer != null) loopPlayer!.setVolume(volume),
    ]);
  }

  Future<void> setPan(double value) async {
    if (_disposed) return;
    pan = value.clamp(-1, 1);
    await Future.wait([
      if (nativeLoop != null) _native('pan', pan),
      if (player != null) player!.setBalance(pan),
      if (loopPlayer != null) loopPlayer!.setBalance(pan),
    ]);
  }

  Future<void> panTo(double target, int durationMs) async {
    if (_disposed) return;
    _pan?.finish();
    _pan = null;
    target = target.clamp(-1, 1);
    if (durationMs <= 0) {
      await setPan(target);
      return;
    }
    final start = pan;
    final ramp = _pan = _AudioRamp(
      durationMs,
      (t) => setPan(start + (target - start) * t),
    );
    if (!suspendWithSession || !_hostSuspended) ramp.resume();
    return ramp.done;
  }

  Future<void> fadeTo(double target, int durationMs) async {
    if (_disposed) return;
    _fade?.finish();
    _fade = null;
    if (durationMs <= 0) {
      await setEffectiveVolume(target);
      return;
    }
    final start = _effectiveVolume;
    final ramp = _fade = _AudioRamp(
      durationMs,
      (t) => setEffectiveVolume(start + (target - start) * t),
    );
    if (!suspendWithSession || !_hostSuspended) ramp.resume();
    return ramp.done;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _fade?.finish();
    _pan?.finish();
    _fade = null;
    _pan = null;
    await _completionSubscription?.cancel();
    _completionSubscription = null;
    await _loopSubscription?.cancel();
    _loopSubscription = null;
    await _playbackChange;
    await Future.wait([
      if (nativeLoop != null) _native('dispose'),
      if (player != null) player!.dispose(),
      if (loopPlayer != null) loopPlayer!.dispose(),
    ]);
  }
}

final class _AudioRamp {
  _AudioRamp(int durationMs, this._apply)
    : _steps = math.max(1, durationMs ~/ _interval.inMilliseconds);

  static const _interval = Duration(milliseconds: 33);
  final int _steps;
  final Future<void> Function(double) _apply;
  final _done = Completer<void>();
  Timer? _timer;
  int _step = 0;
  bool _applying = false;

  Future<void> get done => _done.future;

  void resume() {
    if (_done.isCompleted || _timer != null) return;
    _timer = Timer.periodic(_interval, (_) => unawaited(_advance()));
  }

  Future<void> _advance() async {
    if (_applying || _done.isCompleted) return;
    _applying = true;
    try {
      await _apply(++_step / _steps);
      if (_step == _steps) finish();
    } catch (error, stack) {
      pause();
      if (!_done.isCompleted) _done.completeError(error, stack);
    } finally {
      _applying = false;
    }
  }

  void pause() {
    _timer?.cancel();
    _timer = null;
  }

  void finish() {
    pause();
    if (!_done.isCompleted) _done.complete();
  }
}

String? _string(Object? value) => value is String ? value : null;

int _int(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return 0;
}

double _double(Object? value, double fallback) {
  if (value is num) return value.toDouble();
  return fallback;
}

double _gain(Object? value, {double fallback = 1}) {
  if (value is num) {
    final raw = value.toDouble();
    return raw > 1 ? raw / 1000.0 : raw;
  }
  return fallback;
}

double _pan(Object? value) {
  if (value is num) {
    final raw = value.toDouble();
    return (raw.abs() > 1 ? raw / 1000.0 : raw).clamp(-1, 1);
  }
  return 0;
}

bool _bool(Object? value) => value == true;

String _soundKey(String channel, String id) => '$channel:$id';

const String _bgmOperationKey = 'bgm';
const String _videoAudioOperationKey = 'video-audio';

final class MediaOperationTicket {
  const MediaOperationTicket(this.key, this.epoch, this.generation);

  final String key;
  final int epoch;
  final int generation;
}

/// 为异步媒体命令分配代次，只允许同一 key 的最新命令继续生效。
///
/// 不同 key（例如不同 SE id）仍可并行；[invalidateAll] 用于 stop-all 与销毁。
final class MediaOperationGate {
  int _epoch = 0;
  final Map<String, int> _generations = {};

  MediaOperationTicket begin(String key) {
    final generation = (_generations[key] ?? 0) + 1;
    _generations[key] = generation;
    return MediaOperationTicket(key, _epoch, generation);
  }

  void invalidate(String key) {
    _generations[key] = (_generations[key] ?? 0) + 1;
  }

  void invalidateAll() {
    _epoch += 1;
    _generations.clear();
  }

  bool isCurrent(MediaOperationTicket ticket) {
    return ticket.epoch == _epoch &&
        _generations[ticket.key] == ticket.generation;
  }
}

String _stableBytesId(Uint8List bytes) {
  var first = 2166136261;
  var second = 2246822519;
  for (final byte in bytes) {
    first ^= byte;
    first = (first * 16777619) & 0xffffffff;
    second ^= byte;
    second = (second * 3266489917) & 0xffffffff;
  }
  return '${first.toRadixString(16).padLeft(8, '0')}'
      '${second.toRadixString(16).padLeft(8, '0')}_${bytes.length}';
}

String _stableId(String value) {
  var hash = 2166136261;
  for (final unit in value.codeUnits) {
    hash ^= unit;
    hash = (hash * 16777619) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

String _extension(String path) {
  final slash = path.lastIndexOf('/');
  final dot = path.lastIndexOf('.');
  if (dot <= slash || dot == path.length - 1) return '';
  return path.substring(dot).toLowerCase();
}
