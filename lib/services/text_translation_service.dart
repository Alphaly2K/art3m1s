import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../models/translation_settings.dart';
import '../proto/translation_cache.pb.dart';
import 'logger.dart';

class TextTranslationService {
  TextTranslationService._({
    required this.settings,
    required this.cacheFile,
    required this._patch,
    required this._cache,
  });

  static final _cacheWrites = <String, Future<void>>{};

  final TranslationSettings settings;
  final File cacheFile;
  final Map<String, String> _patch;
  final Map<String, String> _cache;
  final _cacheUpdates = <String, String>{};
  final HttpClient _client = HttpClient();
  final Queue<_TranslationJob> _queue = Queue();
  final Map<String, _TranslationJob> _jobs = {};
  int _activeJobs = 0;
  Timer? _queuePumpTimer;
  Timer? _cacheWriteTimer;
  bool _disposed = false;
  Future<void>? _disposing;

  bool get hostTranslationEnabled =>
      !_disposed && settings.mode != TranslationMode.off;

  bool get hostOnlineEnabled =>
      !_disposed && settings.mode == TranslationMode.online;

  Map<String, String> get hostReplacementTable {
    final replacements = <String, String>{};
    final prefix =
        '${_cacheKey('').split('\u0000').take(6).join('\u0000')}\u0000';
    for (final entry in _cache.entries) {
      if (entry.key.contains('\u0000') && !entry.key.startsWith(prefix)) {
        continue;
      }
      final separator = entry.key.lastIndexOf('\u0000');
      final source = separator < 0
          ? entry.key
          : entry.key.substring(separator + 1);
      if (source.isNotEmpty) replacements[source] = entry.value;
    }
    replacements.addAll(_patch);
    return replacements;
  }

  int get _maxConcurrent => switch (settings.provider) {
    TranslationProvider.baidu || TranslationProvider.youdao => 2,
    TranslationProvider.openAi || TranslationProvider.anthropic => 3,
    TranslationProvider.deepL || TranslationProvider.google => 4,
  };

  static Future<TextTranslationService> create({
    required TranslationSettings settings,
    required String patchPath,
    required File cacheFile,
  }) async {
    final patch = await _loadPatch(patchPath);
    final cachePath = cacheFile.absolute;
    await _cacheWrites[cachePath.path];
    final cache = await _loadCache(cachePath);
    Log.info(
      '[Translation] mode=${settings.mode.name} '
      'provider=${settings.provider.name} '
      'patch=${patch.length} cache=${cache.length}',
    );
    return TextTranslationService._(
      settings: settings,
      cacheFile: cachePath,
      patch: patch,
      cache: cache,
    );
  }

  int inject(String source, Pointer<Uint8> output, int capacity) {
    if (_disposed || settings.mode == TranslationMode.off) return -1;
    final translated =
        _patch[source] ?? _cache[_cacheKey(source)] ?? _cache[source];
    if (translated != null) {
      return _writeUtf8(translated, output, capacity);
    }
    if (settings.mode == TranslationMode.patch || source.trim().isEmpty) {
      return -1;
    }
    return -2;
  }

  Future<String?> translate(String source, {String? ruby}) async {
    if (_disposed || settings.mode == TranslationMode.off) return null;
    final known =
        _patch[source] ??
        _cache[_cacheKey(source, ruby: ruby)] ??
        _cache[_cacheKey(source)] ??
        _cache[source];
    if (known != null) return known;
    if (settings.mode != TranslationMode.online) return null;

    try {
      final translated = await _TranslationApiClient(
        settings,
        _client,
      ).translate(source, ruby: ruby);
      if (_disposed || translated == null || translated.isEmpty) return null;
      _storeTranslation(_cacheKey(source, ruby: ruby), translated);
      _scheduleCacheWrite();
      return translated;
    } catch (error, stackTrace) {
      if (_disposed) return null;
      Log.error('[Translation:${settings.provider.label}] 在线翻译失败: $error');
      Log.debug(stackTrace.toString());
      return null;
    }
  }

  /// 把在线翻译放入去重的有限并发队列并立即返回。
  ///
  /// Dart 的 HttpClient 本身是异步 I/O，无需为网络请求创建 isolate；并发槽位
  /// 可以同时等待多个服务响应，又不会无限制地触发供应商限流。
  void enqueue(
    String source, {
    String? ruby,
    required void Function(String? translation) onComplete,
  }) {
    if (_disposed || settings.mode == TranslationMode.off) {
      scheduleMicrotask(() => onComplete(null));
      return;
    }
    final known =
        _patch[source] ??
        _cache[_cacheKey(source, ruby: ruby)] ??
        _cache[_cacheKey(source)] ??
        _cache[source];
    if (known != null || settings.mode != TranslationMode.online) {
      scheduleMicrotask(() => onComplete(known));
      return;
    }

    final key = _cacheKey(source, ruby: ruby);
    final existing = _jobs[key];
    if (existing != null) {
      existing.callbacks.add(onComplete);
      return;
    }
    if (_jobs.length >= 512) {
      Log.warn('[Translation] 后台队列已满，暂时保留原文');
      scheduleMicrotask(() => onComplete(null));
      return;
    }

    final job = _TranslationJob(key, source, ruby, onComplete);
    _jobs[key] = job;
    _queue.add(job);
    _scheduleQueuePump();
  }

  void _scheduleQueuePump() {
    if (_disposed || _queuePumpTimer != null) return;
    // 同一段剧情常被 ruby/rt/font 标签拆成多个紧邻的 ScenarioText。
    // 稍等一个很短的窗口，把这些片段放进同一次 LLM 请求，既保留样式跨度，
    // 又让模型看到完整上下文。
    _queuePumpTimer = Timer(const Duration(milliseconds: 12), () {
      _queuePumpTimer = null;
      _pumpQueue();
    });
  }

  void _pumpQueue() {
    if (_disposed) return;
    while (_activeJobs < _maxConcurrent && _queue.isNotEmpty) {
      final jobs = <_TranslationJob>[];
      final batchSize = settings.provider.usesLlmProtocol ? 12 : 1;
      while (jobs.length < batchSize && _queue.isNotEmpty) {
        jobs.add(_queue.removeFirst());
      }
      _activeJobs++;
      unawaited(_runJobs(jobs));
    }
  }

  Future<void> _runJobs(List<_TranslationJob> jobs) async {
    var translated = List<String?>.filled(jobs.length, null);
    try {
      final values = await _TranslationApiClient(settings, _client)
          .translateBatch([
            for (final job in jobs) _TranslationInput(job.source, job.ruby),
          ]);
      if (!_disposed) {
        translated = values;
        for (var i = 0; i < jobs.length; i++) {
          final value = translated[i];
          if (value == null || value.isEmpty) continue;
          _storeTranslation(jobs[i].key, value);
        }
        if (translated.any((value) => value != null)) {
          _scheduleCacheWrite();
        }
      }
    } catch (error, stackTrace) {
      if (!_disposed) {
        Log.error('[Translation:${settings.provider.label}] 在线翻译失败: $error');
        Log.debug(stackTrace.toString());
      }
    } finally {
      _activeJobs--;
      for (var i = 0; i < jobs.length; i++) {
        final job = jobs[i];
        if (identical(_jobs.remove(job.key), job)) {
          for (final callback in job.callbacks) {
            try {
              callback(translated[i]);
            } catch (error) {
              Log.warn('[Translation] 回填回调失败: $error');
            }
          }
        }
      }
      _pumpQueue();
    }
  }

  String _cacheKey(String source, {String? ruby}) {
    return [
      'v3',
      settings.provider.name,
      settings.endpoint.trim(),
      settings.model.trim(),
      settings.sourceLanguage,
      settings.targetLanguage,
      ruby ?? '',
      source,
    ].join('\u0000');
  }

  void _storeTranslation(String key, String value) {
    _cache[key] = value;
    _cacheUpdates[key] = value;
  }

  void _scheduleCacheWrite() {
    _cacheWriteTimer?.cancel();
    _cacheWriteTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(_writeCache());
    });
  }

  Future<void> _writeCache() {
    if (_cacheUpdates.isEmpty) return Future<void>.value();
    final path = cacheFile.path;
    final previous = _cacheWrites[path] ?? Future<void>.value();
    late final Future<void> write;
    write = previous
        .then((_) async {
          if (_cacheUpdates.isEmpty) return;
          final updates = Map<String, String>.of(_cacheUpdates);
          final temporary = File('$path.tmp');
          try {
            await cacheFile.parent.create(recursive: true);
            // Other services can have opened the same cache before our updates.
            final existing = await _loadCache(cacheFile);
            final message = TranslationCache()
              ..entries.addAll({...existing, ...updates});
            await temporary.writeAsBytes(message.writeToBuffer(), flush: true);
            await temporary.rename(path);
            _cacheUpdates.removeWhere((key, value) => updates[key] == value);
          } catch (error) {
            Log.warn('[Translation] 写入缓存失败: $error');
          } finally {
            try {
              if (await temporary.exists()) await temporary.delete();
            } on FileSystemException catch (error) {
              Log.warn('[Translation] 清理临时缓存失败: $error');
            }
          }
        })
        .whenComplete(() {
          if (identical(_cacheWrites[path], write)) _cacheWrites.remove(path);
        });
    _cacheWrites[path] = write;
    return write;
  }

  Future<void> dispose() => _disposing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _cacheWriteTimer?.cancel();
    _queuePumpTimer?.cancel();
    _queue.clear();
    _jobs.clear();
    _client.close(force: true);
    await _writeCache();
  }

  static int _writeUtf8(String value, Pointer<Uint8> output, int capacity) {
    final bytes = utf8.encode(value);
    if (bytes.length > capacity) {
      Log.warn('[Translation] 译文超过 core 注入缓冲区，保持原文');
      return -1;
    }
    output.asTypedList(capacity).setRange(0, bytes.length, bytes);
    return bytes.length;
  }

  static Future<Map<String, String>> _loadPatch(String path) async {
    if (path.trim().isEmpty) return {};
    final file = File(path);
    if (!await file.exists()) {
      Log.warn('[Translation] 对照文件不存在: $path');
      return {};
    }
    try {
      final content = await file.readAsString();
      final lower = path.toLowerCase();
      if (lower.endsWith('.tsv')) return _parseTsv(content);
      if (lower.endsWith('.jsonl')) return _parseJsonLines(content);
      return _parseJson(content);
    } catch (error) {
      Log.error('[Translation] 读取对照文件失败: $error');
      return {};
    }
  }

  static Future<Map<String, String>> _loadCache(File file) async {
    if (!await file.exists()) return {};
    try {
      return Map<String, String>.from(
        TranslationCache.fromBuffer(await file.readAsBytes()).entries,
      );
    } catch (error) {
      Log.warn('[Translation] 忽略损坏的翻译缓存: $error');
      return {};
    }
  }

  static Map<String, String> _parseJson(String content) {
    final decoded = jsonDecode(content);
    if (decoded is Map) {
      return {
        for (final entry in decoded.entries)
          if (entry.value is String)
            entry.key.toString(): entry.value as String,
      };
    }
    if (decoded is List) {
      return {
        for (final item in decoded)
          if (item is Map &&
              item['source'] is String &&
              (item['translation'] is String || item['target'] is String))
            item['source'] as String:
                (item['translation'] ?? item['target']) as String,
      };
    }
    throw const FormatException('JSON 必须是字符串映射或条目数组');
  }

  static Map<String, String> _parseJsonLines(String content) {
    final result = <String, String>{};
    for (final line in const LineSplitter().convert(content)) {
      if (line.trim().isEmpty) continue;
      final item = jsonDecode(line);
      if (item is Map && item['source'] is String) {
        final target = item['translation'] ?? item['target'];
        if (target is String) result[item['source'] as String] = target;
      }
    }
    return result;
  }

  static Map<String, String> _parseTsv(String content) {
    final result = <String, String>{};
    for (final line in const LineSplitter().convert(content)) {
      if (line.trim().isEmpty || line.trimLeft().startsWith('#')) continue;
      final tab = line.indexOf('\t');
      if (tab <= 0) continue;
      result[line.substring(0, tab)] = line.substring(tab + 1);
    }
    return result;
  }
}

class _TranslationJob {
  _TranslationJob(
    this.key,
    this.source,
    this.ruby,
    void Function(String? translation) callback,
  ) : callbacks = [callback];

  final String key;
  final String source;
  final String? ruby;
  final List<void Function(String? translation)> callbacks;
}

class _TranslationInput {
  const _TranslationInput(this.source, this.ruby);

  final String source;
  final String? ruby;
}

class _TranslationApiClient {
  const _TranslationApiClient(this.settings, this.client);

  final TranslationSettings settings;
  final HttpClient client;

  Future<String?> translate(String source, {String? ruby}) async {
    return (await translateBatch([_TranslationInput(source, ruby)])).first;
  }

  Future<List<String?>> translateBatch(List<_TranslationInput> inputs) async {
    if (inputs.isEmpty) return const [];
    if (settings.provider.usesLlmProtocol) {
      return _withRetry(() {
        return switch (settings.provider) {
          TranslationProvider.openAi => _translateOpenAi(inputs),
          TranslationProvider.anthropic => _translateAnthropic(inputs),
          _ => throw StateError('unreachable LLM provider'),
        };
      });
    }
    return Future.wait([
      for (final input in inputs)
        switch (settings.provider) {
          TranslationProvider.deepL => _translateDeepL(
            input.source,
            input.ruby,
          ),
          TranslationProvider.google => _translateGoogle(input.source),
          TranslationProvider.baidu => _translateBaidu(input.source),
          TranslationProvider.youdao => _translateYoudao(input.source),
          _ => throw StateError('unreachable translation provider'),
        },
    ]);
  }

  Future<List<String?>> _translateOpenAi(List<_TranslationInput> inputs) async {
    final endpoint = _endpoint();
    final headers = <String, String>{};
    if (settings.apiKey.trim().isNotEmpty) {
      headers[HttpHeaders.authorizationHeader] =
          'Bearer ${settings.apiKey.trim()}';
    }
    final prompt = _batchSystemPrompt(inputs.length);
    final input = _batchInput(inputs);
    final useResponses = endpoint.path.endsWith('/responses');
    final maxTokens = _maxOutputTokens(inputs);
    final body = useResponses
        ? <String, dynamic>{
            'model': _required(settings.model, 'Model'),
            'instructions': prompt,
            'input': input,
            'max_output_tokens': maxTokens,
          }
        : <String, dynamic>{
            'model': _required(settings.model, 'Model'),
            'temperature': 0,
            'max_tokens': maxTokens,
            'messages': [
              {'role': 'system', 'content': prompt},
              {'role': 'user', 'content': input},
            ],
          };
    if (_isDeepSeek(endpoint)) {
      body['thinking'] = {'type': 'disabled'};
      body['response_format'] = {'type': 'json_object'};
    }
    final decoded = await _postJson(endpoint, body, headers: headers);
    _throwApiError(decoded);
    _ensureOpenAiCompleted(decoded, responses: useResponses);
    return _parseBatchResponse(_extractOpenAi(decoded), inputs);
  }

  Future<List<String?>> _translateAnthropic(
    List<_TranslationInput> inputs,
  ) async {
    final decoded = await _postJson(
      _endpoint(),
      {
        'model': _required(settings.model, 'Model'),
        'max_tokens': _maxOutputTokens(inputs),
        'system': _batchSystemPrompt(inputs.length),
        'messages': [
          {'role': 'user', 'content': _batchInput(inputs)},
        ],
      },
      headers: {
        'x-api-key': _required(settings.apiKey, 'API Key'),
        'anthropic-version': '2023-06-01',
      },
    );
    _throwApiError(decoded);
    final stopReason = decoded is Map
        ? decoded['stop_reason']?.toString()
        : null;
    if (stopReason != null &&
        stopReason != 'end_turn' &&
        stopReason != 'stop_sequence') {
      throw _IncompleteTranslationException(
        'Anthropic stop_reason=$stopReason',
      );
    }
    final content = decoded is Map ? decoded['content'] : null;
    if (content is List) {
      for (final block in content) {
        if (block is Map &&
            block['type'] == 'text' &&
            block['text'] is String) {
          return _parseBatchResponse(block['text'] as String, inputs);
        }
      }
    }
    throw const FormatException('Anthropic 响应缺少文本内容');
  }

  Future<String?> _translateDeepL(String source, String? ruby) async {
    final body = <String, dynamic>{
      'text': [source],
      'target_lang': _providerLanguage(settings.targetLanguage, target: true),
      'preserve_formatting': true,
    };
    if (ruby != null && ruby.isNotEmpty) {
      // DeepL does not translate context, but uses it to disambiguate the text.
      body['context'] = 'Ruby reading: $ruby';
    }
    final sourceLanguage = _providerLanguage(
      settings.sourceLanguage,
      target: false,
    );
    if (sourceLanguage != 'AUTO') body['source_lang'] = sourceLanguage;
    final decoded = await _postJson(
      _endpoint(),
      body,
      headers: {
        HttpHeaders.authorizationHeader:
            'DeepL-Auth-Key ${_required(settings.apiKey, 'API Key')}',
      },
    );
    _throwApiError(decoded);
    final translations = decoded is Map ? decoded['translations'] : null;
    if (translations is List &&
        translations.isNotEmpty &&
        translations.first is Map) {
      return (translations.first as Map)['text']?.toString().trim();
    }
    return null;
  }

  Future<String?> _translateGoogle(String source) async {
    final endpoint = _endpoint().replace(
      queryParameters: {
        ..._endpoint().queryParameters,
        'key': _required(settings.apiKey, 'API Key'),
      },
    );
    final body = <String, dynamic>{
      'q': source,
      'target': _providerLanguage(settings.targetLanguage, target: true),
      'format': 'text',
    };
    final sourceLanguage = _providerLanguage(
      settings.sourceLanguage,
      target: false,
    );
    if (sourceLanguage != 'auto') body['source'] = sourceLanguage;
    final decoded = await _postJson(endpoint, body);
    _throwApiError(decoded);
    final data = decoded is Map ? decoded['data'] : null;
    final translations = data is Map ? data['translations'] : null;
    if (translations is List &&
        translations.isNotEmpty &&
        translations.first is Map) {
      final translated = (translations.first as Map)['translatedText'];
      if (translated is String) return _decodeHtmlEntities(translated).trim();
    }
    return null;
  }

  Future<String?> _translateBaidu(String source) async {
    final appId = _required(settings.appId, 'APP ID');
    final secret = _required(settings.appSecret, '密钥');
    final salt = DateTime.now().microsecondsSinceEpoch.toString();
    final sign = md5
        .convert(utf8.encode('$appId$source$salt$secret'))
        .toString();
    final decoded = await _postForm(_endpoint(), {
      'q': source,
      'from': _providerLanguage(settings.sourceLanguage, target: false),
      'to': _providerLanguage(settings.targetLanguage, target: true),
      'appid': appId,
      'salt': salt,
      'sign': sign,
    });
    if (decoded is Map && decoded['error_code'] != null) {
      throw FormatException(
        '百度错误 ${decoded['error_code']}: ${decoded['error_msg'] ?? ''}',
      );
    }
    final results = decoded is Map ? decoded['trans_result'] : null;
    if (results is List) {
      return results
          .whereType<Map>()
          .map((item) => item['dst']?.toString())
          .whereType<String>()
          .join('\n')
          .trim();
    }
    return null;
  }

  Future<String?> _translateYoudao(String source) async {
    final appId = _required(settings.appId, '应用 ID');
    final secret = _required(settings.appSecret, '应用密钥');
    final now = DateTime.now();
    final salt = now.microsecondsSinceEpoch.toString();
    final curtime = (now.millisecondsSinceEpoch ~/ 1000).toString();
    final input = source.length <= 20
        ? source
        : '${source.substring(0, 10)}${source.length}'
              '${source.substring(source.length - 10)}';
    final sign = sha256
        .convert(utf8.encode('$appId$input$salt$curtime$secret'))
        .toString();
    final decoded = await _postForm(_endpoint(), {
      'q': source,
      'from': _providerLanguage(settings.sourceLanguage, target: false),
      'to': _providerLanguage(settings.targetLanguage, target: true),
      'appKey': appId,
      'salt': salt,
      'sign': sign,
      'signType': 'v3',
      'curtime': curtime,
    });
    if (decoded is Map && decoded['errorCode']?.toString() != '0') {
      throw FormatException('有道错误 ${decoded['errorCode']}');
    }
    final translations = decoded is Map ? decoded['translation'] : null;
    if (translations is List) {
      return translations.map((item) => item.toString()).join('\n').trim();
    }
    return null;
  }

  Uri _endpoint() {
    final raw = settings.endpoint.trim().isEmpty
        ? settings.provider.defaultEndpoint
        : settings.endpoint.trim();
    final endpoint = Uri.tryParse(raw);
    if (endpoint == null || !endpoint.hasScheme || !endpoint.hasAuthority) {
      throw const FormatException('翻译 API 地址无效');
    }
    return endpoint;
  }

  String _batchSystemPrompt(int count) {
    return 'Translate $count ordered visual-novel text segment(s) from '
        '${settings.sourceLanguage} to ${settings.targetLanguage}. Neighboring '
        'segments belong to the same passage, so use all segments as context, '
        'but return one translation for every input id without merging, '
        'omitting, or reordering them. Preserve names, punctuation, line '
        'breaks, formatting markers, and control-like tokens. Ruby is reading '
        'context only; do not repeat it. Return JSON only in exactly this '
        'shape: {"translations":[{"id":0,"translation":"..."}]}. '
        'Do not add notes, alternatives, arrows, or markdown.';
  }

  String _batchInput(List<_TranslationInput> inputs) {
    return jsonEncode({
      'segments': [
        for (var i = 0; i < inputs.length; i++)
          {
            'id': i,
            'text': inputs[i].source,
            if (inputs[i].ruby?.isNotEmpty == true) 'ruby': inputs[i].ruby,
          },
      ],
    });
  }

  int _maxOutputTokens(List<_TranslationInput> inputs) {
    final sourceCharacters = inputs.fold<int>(
      0,
      (total, input) => total + input.source.runes.length,
    );
    return (sourceCharacters * 4 + 512).clamp(1024, 8192).toInt();
  }

  bool _isDeepSeek(Uri endpoint) {
    return endpoint.host.toLowerCase().endsWith('deepseek.com') ||
        settings.model.toLowerCase().startsWith('deepseek-');
  }

  Future<T> _withRetry<T>(Future<T> Function() request) async {
    Object? lastError;
    StackTrace? lastStackTrace;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await request();
      } catch (error, stackTrace) {
        lastError = error;
        lastStackTrace = stackTrace;
        if (attempt == 2 || !_isRetryable(error)) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
      }
    }
    Error.throwWithStackTrace(lastError!, lastStackTrace!);
  }

  bool _isRetryable(Object error) {
    if (error is SocketException ||
        error is TimeoutException ||
        error is _IncompleteTranslationException) {
      return true;
    }
    if (error is _TranslationHttpException) {
      return error.statusCode == 408 ||
          error.statusCode == 409 ||
          error.statusCode == 429 ||
          error.statusCode >= 500;
    }
    // DeepSeek documents occasional empty JSON-mode responses. Retry malformed
    // or empty model output, but do not broadly retry protocol errors elsewhere.
    return error is FormatException &&
        _isDeepSeek(_endpoint()) &&
        !error.message.toString().contains('未填写');
  }

  List<String?> _parseBatchResponse(
    String? raw,
    List<_TranslationInput> inputs,
  ) {
    if (raw == null || raw.trim().isEmpty) {
      throw const FormatException('翻译响应为空');
    }
    final cleaned = raw
        .trim()
        .replaceFirst(RegExp(r'^```(?:json)?\s*', caseSensitive: false), '')
        .replaceFirst(RegExp(r'\s*```$'), '')
        .trim();

    dynamic decoded;
    try {
      decoded = jsonDecode(cleaned);
    } on FormatException {
      if (inputs.length == 1) {
        return [_validateTranslation(inputs.first.source, cleaned)];
      }
      rethrow;
    }

    final values = List<String?>.filled(inputs.length, null);
    if (decoded is Map &&
        decoded['translation'] is String &&
        inputs.length == 1) {
      values[0] = _validateTranslation(
        inputs[0].source,
        decoded['translation'] as String,
      );
    } else {
      final translations = decoded is Map ? decoded['translations'] : decoded;
      if (translations is! List) {
        throw const FormatException('翻译 JSON 缺少 translations 数组');
      }
      for (var index = 0; index < translations.length; index++) {
        final item = translations[index];
        final id = item is Map
            ? int.tryParse(item['id']?.toString() ?? '') ?? index
            : index;
        final text = item is Map ? item['translation'] : item;
        if (id < 0 || id >= values.length || text is! String) continue;
        values[id] = _validateTranslation(inputs[id].source, text);
      }
    }
    if (values.every((value) => value == null)) {
      throw const FormatException('翻译响应没有可用译文');
    }
    return values;
  }

  String? _validateTranslation(String source, String translated) {
    final value = translated.trim();
    if (value.isEmpty) return null;
    final target = _canonicalLanguage(settings.targetLanguage);
    if (value == source.trim() &&
        target.startsWith('zh') &&
        RegExp(r'[\u3040-\u30ff]').hasMatch(source)) {
      Log.warn('[Translation] 模型原样返回了含假名的原文，结果未写入缓存');
      return null;
    }
    return value;
  }

  String _providerLanguage(String raw, {required bool target}) {
    final canonical = _canonicalLanguage(raw);
    return switch (settings.provider) {
      TranslationProvider.deepL => switch (canonical) {
        'auto' => 'AUTO',
        'zh-CN' => target ? 'ZH-HANS' : 'ZH',
        'zh-TW' => target ? 'ZH-HANT' : 'ZH',
        'en' => target ? 'EN-US' : 'EN',
        _ => canonical.toUpperCase(),
      },
      TranslationProvider.baidu => switch (canonical) {
        'ja' => 'jp',
        'zh-CN' => 'zh',
        'zh-TW' => 'cht',
        _ => canonical,
      },
      TranslationProvider.youdao => switch (canonical) {
        'zh-CN' => 'zh-CHS',
        'zh-TW' => 'zh-CHT',
        _ => canonical,
      },
      _ => canonical,
    };
  }

  static String _canonicalLanguage(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'auto' || '自动' || '自动检测' => 'auto',
      'ja' || 'jp' || '日语' || '日本語' || 'japanese' => 'ja',
      'zh' ||
      'zh-cn' ||
      'zh-hans' ||
      'zh-chs' ||
      '中文' ||
      '简体中文' ||
      'chinese' => 'zh-CN',
      'zh-tw' || 'zh-hant' || 'zh-cht' || '繁体中文' => 'zh-TW',
      'en' || '英语' || '英文' || 'english' => 'en',
      'ko' || '韩语' || '朝鲜语' || 'korean' => 'ko',
      'fr' || '法语' || 'french' => 'fr',
      'de' || '德语' || 'german' => 'de',
      'es' || '西班牙语' || 'spanish' => 'es',
      'ru' || '俄语' || 'russian' => 'ru',
      'pt' || '葡萄牙语' || 'portuguese' => 'pt',
      final value => value,
    };
  }

  Future<dynamic> _postJson(
    Uri endpoint,
    Map<String, dynamic> body, {
    Map<String, String> headers = const {},
  }) async {
    final request = await client
        .postUrl(endpoint)
        .timeout(const Duration(seconds: 15));
    request.headers.contentType = ContentType.json;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    headers.forEach(request.headers.set);
    request.write(jsonEncode(body));
    return _readResponse(request, endpoint);
  }

  Future<dynamic> _postForm(Uri endpoint, Map<String, String> fields) async {
    final request = await client
        .postUrl(endpoint)
        .timeout(const Duration(seconds: 15));
    request.headers.contentType = ContentType(
      'application',
      'x-www-form-urlencoded',
      charset: 'utf-8',
    );
    request.write(Uri(queryParameters: fields).query);
    return _readResponse(request, endpoint);
  }

  Future<dynamic> _readResponse(HttpClientRequest request, Uri endpoint) async {
    late HttpClientResponse response;
    late String body;
    try {
      response = await request.close().timeout(const Duration(seconds: 60));
      body = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 60));
    } catch (error, stackTrace) {
      request.abort(error, stackTrace);
      rethrow;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _TranslationHttpException(
        response.statusCode,
        _shorten(body, 400),
        endpoint,
      );
    }
    try {
      return jsonDecode(body);
    } on FormatException {
      throw FormatException('API 返回的不是 JSON: ${_shorten(body, 200)}');
    }
  }

  static void _throwApiError(dynamic decoded) {
    if (decoded is! Map || decoded['error'] == null) return;
    final error = decoded['error'];
    if (error is Map) {
      throw FormatException(
        '${error['type'] ?? error['code'] ?? 'API error'}: '
        '${error['message'] ?? error}',
      );
    }
    throw FormatException(error.toString());
  }

  static String? _extractOpenAi(dynamic decoded) {
    if (decoded is! Map) return null;
    final direct = decoded['output_text'];
    if (direct is String) return direct.trim();

    final choices = decoded['choices'];
    if (choices is List && choices.isNotEmpty && choices.first is Map) {
      final message = (choices.first as Map)['message'];
      if (message is Map) {
        final content = message['content'];
        if (content is String) return content.trim();
        if (content is List) {
          final parts = <String>[];
          for (final part in content) {
            if (part is Map && part['text'] is String) {
              parts.add(part['text'] as String);
            }
          }
          if (parts.isNotEmpty) return parts.join().trim();
        }
      }
      if ((choices.first as Map)['text'] is String) {
        return ((choices.first as Map)['text'] as String).trim();
      }
    }

    final output = decoded['output'];
    if (output is List) {
      final parts = <String>[];
      for (final item in output) {
        if (item is! Map || item['content'] is! List) continue;
        for (final content in item['content'] as List) {
          if (content is Map &&
              (content['type'] == null || content['type'] == 'output_text') &&
              content['text'] is String) {
            parts.add(content['text'] as String);
          }
        }
      }
      if (parts.isNotEmpty) return parts.join().trim();
    }
    return null;
  }

  static void _ensureOpenAiCompleted(
    dynamic decoded, {
    required bool responses,
  }) {
    if (decoded is! Map) throw const FormatException('API 响应不是对象');
    if (responses) {
      final status = decoded['status']?.toString();
      if (status == 'incomplete' || status == 'failed') {
        final reason = decoded['incomplete_details'] is Map
            ? (decoded['incomplete_details'] as Map)['reason']
            : decoded['error'];
        throw _IncompleteTranslationException(
          'Responses status=$status reason=${reason ?? 'unknown'}',
        );
      }
      return;
    }
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) return;
    final finishReason = (choices.first as Map)['finish_reason']?.toString();
    if (finishReason != null && finishReason != 'stop') {
      throw _IncompleteTranslationException(
        'Chat Completions finish_reason=$finishReason',
      );
    }
  }

  static String _required(String value, String field) {
    final result = value.trim();
    if (result.isEmpty) throw FormatException('$field 未填写');
    return result;
  }

  static String _decodeHtmlEntities(String value) {
    return value
        .replaceAllMapped(RegExp(r'&#(x?[0-9A-Fa-f]+);'), (match) {
          final raw = match.group(1)!;
          final radix = raw.startsWith('x') ? 16 : 10;
          final digits = raw.startsWith('x') ? raw.substring(1) : raw;
          final codePoint = int.tryParse(digits, radix: radix);
          return codePoint == null
              ? match.group(0)!
              : String.fromCharCode(codePoint);
        })
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&');
  }

  static String _shorten(String value, int maxLength) {
    return value.length <= maxLength
        ? value
        : '${value.substring(0, maxLength)}...';
  }
}

class _IncompleteTranslationException implements Exception {
  const _IncompleteTranslationException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _TranslationHttpException implements Exception {
  const _TranslationHttpException(this.statusCode, this.body, this.uri);

  final int statusCode;
  final String body;
  final Uri uri;

  @override
  String toString() => 'HTTP $statusCode: $body, uri = $uri';
}
