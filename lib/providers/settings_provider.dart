import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/host_ui_theme.dart';
import '../models/translation_settings.dart';
import '../models/render_output.dart';
import '../services/logger.dart';
import '../services/telemetry_service.dart';

final settingsProvider = StateNotifierProvider<SettingsNotifier, SettingsState>(
  (ref) {
    return SettingsNotifier();
  },
);

class SettingsState {
  final bool debugMode;
  final bool damageVisualization;
  final bool profilerOverlay;
  final bool debugOverlay;
  final bool showFps;
  final bool mobileTouchpadEnabled;
  final bool crashReportingEnabled;
  final int backend; // 3 = native Metal, 0 = CGL, 1 = GL/ANGLE
  final bool anime4k;
  final RenderOutputMode renderOutputMode;
  final int customRenderWidth;
  final int customRenderHeight;
  final HostUiTheme hostUiTheme;
  final TranslationSettings translation;

  const SettingsState({
    this.debugMode = false,
    this.damageVisualization = false,
    this.profilerOverlay = false,
    this.debugOverlay = false,
    this.showFps = false,
    this.mobileTouchpadEnabled = false,
    this.crashReportingEnabled = false,
    this.backend = 0,
    this.anime4k = false,
    this.renderOutputMode = RenderOutputMode.matchDisplay,
    this.customRenderWidth = 2560,
    this.customRenderHeight = 1440,
    this.hostUiTheme = HostUiTheme.material,
    this.translation = const TranslationSettings(),
  });

  SettingsState copyWith({
    bool? debugMode,
    bool? damageVisualization,
    bool? profilerOverlay,
    bool? debugOverlay,
    bool? showFps,
    bool? mobileTouchpadEnabled,
    bool? crashReportingEnabled,
    int? backend,
    bool? anime4k,
    RenderOutputMode? renderOutputMode,
    int? customRenderWidth,
    int? customRenderHeight,
    HostUiTheme? hostUiTheme,
    TranslationSettings? translation,
  }) {
    return SettingsState(
      debugMode: debugMode ?? this.debugMode,
      damageVisualization: damageVisualization ?? this.damageVisualization,
      profilerOverlay: profilerOverlay ?? this.profilerOverlay,
      debugOverlay: debugOverlay ?? this.debugOverlay,
      showFps: showFps ?? this.showFps,
      mobileTouchpadEnabled:
          mobileTouchpadEnabled ?? this.mobileTouchpadEnabled,
      crashReportingEnabled:
          crashReportingEnabled ?? this.crashReportingEnabled,
      backend: backend ?? this.backend,
      anime4k: anime4k ?? this.anime4k,
      renderOutputMode: renderOutputMode ?? this.renderOutputMode,
      customRenderWidth: customRenderWidth ?? this.customRenderWidth,
      customRenderHeight: customRenderHeight ?? this.customRenderHeight,
      hostUiTheme: hostUiTheme ?? this.hostUiTheme,
      translation: translation ?? this.translation,
    );
  }
}

class SettingsNotifier extends StateNotifier<SettingsState> {
  static const _translationApiKey = 'translation_api_key';
  final Completer<void> _ready = Completer<void>();
  final Map<TranslationProvider, TranslationProviderConfig>
  _translationProviderConfigs = {};

  SettingsNotifier() : super(const SettingsState()) {
    _load();
  }

  Future<void> get ready => _ready.future;

  int getDefaultBackend() {
    if (Platform.isIOS || Platform.isMacOS) {
      return 3; // Metal
    } else {
      if (Platform.isAndroid) {
        return 1; // OpenGLES
      } else {
        return 2; // Vulkan
      }
    }
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final debugMode = prefs.getBool('debug_mode') ?? false;
      Log.setDebugEnabled(debugMode);
      final modeName = prefs.getString('translation_mode');
      final mode = TranslationMode.values
          .where((value) => value.name == modeName)
          .firstOrNull;
      final providerName = prefs.getString('translation_provider');
      final provider = TranslationProvider.values
          .where((value) => value.name == providerName)
          .firstOrNull;
      final selectedProvider = provider ?? TranslationProvider.openAi;
      _loadTranslationProviderConfigs(
        prefs.getString('translation_provider_configs'),
      );
      final hasFlatProviderConfig =
          providerName != null ||
          prefs.containsKey('translation_endpoint') ||
          prefs.containsKey(_translationApiKey) ||
          prefs.containsKey('translation_app_id') ||
          prefs.containsKey('translation_app_secret') ||
          prefs.containsKey('translation_model');
      final legacyConfig = TranslationProviderConfig(
        endpoint:
            prefs.getString('translation_endpoint') ??
            TranslationSettings.legacyDefaultEndpoint,
        apiKey: prefs.getString(_translationApiKey) ?? '',
        appId: prefs.getString('translation_app_id') ?? '',
        appSecret: prefs.getString('translation_app_secret') ?? '',
        model:
            prefs.getString('translation_model') ??
            TranslationSettings.defaultModel,
      );
      _translationProviderConfigs.putIfAbsent(
        selectedProvider,
        () => hasFlatProviderConfig
            ? legacyConfig
            : TranslationProviderConfig.defaults(selectedProvider),
      );
      final providerConfig =
          _translationProviderConfigs[selectedProvider] ??
          TranslationProviderConfig.defaults(selectedProvider);
      state = SettingsState(
        debugMode: debugMode,
        damageVisualization:
            debugMode && (prefs.getBool('damage_visualization') ?? false),
        profilerOverlay:
            debugMode && (prefs.getBool('profiler_overlay') ?? false),
        debugOverlay:
            prefs.getBool('debug_overlay') ??
            prefs.getBool('debugOverlay') ??
            false,
        showFps: prefs.getBool('show_fps') ?? false,
        mobileTouchpadEnabled:
            prefs.getBool('mobile_touchpad_enabled') ?? false,
        crashReportingEnabled:
            prefs.getBool('crash_reporting_enabled') ?? false,
        backend:
            prefs.getInt('gfx_backend') ??
            getDefaultBackend(), // default: ANGLE Vulkan
        anime4k: prefs.getBool('anime4k') ?? false,
        renderOutputMode:
            RenderOutputMode.values
                .where(
                  (value) =>
                      value.name == prefs.getString('render_output_mode'),
                )
                .firstOrNull ??
            RenderOutputMode.matchDisplay,
        customRenderWidth: (prefs.getInt('custom_render_width') ?? 2560)
            .clamp(1, 16384)
            .toInt(),
        customRenderHeight: (prefs.getInt('custom_render_height') ?? 1440)
            .clamp(1, 16384)
            .toInt(),
        hostUiTheme: HostUiTheme.byName(prefs.getString('host_ui_theme')),
        translation: TranslationSettings(
          mode: mode ?? TranslationMode.off,
          // First-generation online settings had no provider field and used
          // the OpenAI-compatible endpoint, so missing values map to OpenAI.
          provider: selectedProvider,
          endpoint: providerConfig.endpoint,
          apiKey: providerConfig.apiKey,
          appId: providerConfig.appId,
          appSecret: providerConfig.appSecret,
          model: providerConfig.model,
          sourceLanguage:
              prefs.getString('translation_source_language') ?? '日语',
          targetLanguage:
              prefs.getString('translation_target_language') ?? '简体中文',
        ),
      );
      TelemetryService.instance.setEnabled(
        prefs.getBool('crash_reporting_enabled') ?? false,
      );
    } catch (error) {
      Log.error('[Settings] 设置读取失败，使用默认值: $error');
    } finally {
      if (!_ready.isCompleted) _ready.complete();
    }
  }

  Future<void> setDebugMode(bool v) async {
    Log.setDebugEnabled(v);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('debug_mode', v);
    if (!v) {
      await Future.wait([
        prefs.setBool('damage_visualization', false),
        prefs.setBool('profiler_overlay', false),
      ]);
    }
    state = state.copyWith(
      debugMode: v,
      damageVisualization: v ? state.damageVisualization : false,
      profilerOverlay: v ? state.profilerOverlay : false,
    );
  }

  Future<void> setDamageVisualization(bool v) async {
    final enabled = state.debugMode && v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('damage_visualization', enabled);
    state = state.copyWith(damageVisualization: enabled);
  }

  Future<void> setProfilerOverlay(bool v) async {
    final enabled = state.debugMode && v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('profiler_overlay', enabled);
    state = state.copyWith(profilerOverlay: enabled);
  }

  Future<void> setDebugOverlay(bool v) async {
    Log.setOverlay(v);
    state = state.copyWith(debugOverlay: v);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('debug_overlay', v);
  }

  Future<void> setShowFps(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('show_fps', v);
    state = state.copyWith(showFps: v);
  }

  Future<void> setMobileTouchpadEnabled(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('mobile_touchpad_enabled', v);
    state = state.copyWith(mobileTouchpadEnabled: v);
  }

  Future<void> setCrashReportingEnabled(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('crash_reporting_enabled', v);
    TelemetryService.instance.setEnabled(v);
    state = state.copyWith(crashReportingEnabled: v);
  }

  Future<void> setBackend(int v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('gfx_backend', v);
    state = state.copyWith(backend: v);
  }

  Future<void> setAnime4k(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('anime4k', enabled);
    state = state.copyWith(anime4k: enabled);
  }

  Future<void> setRenderOutputMode(RenderOutputMode value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('render_output_mode', value.name);
    state = state.copyWith(renderOutputMode: value);
  }

  Future<void> setCustomRenderSize(int width, int height) async {
    width = width.clamp(1, 16384).toInt();
    height = height.clamp(1, 16384).toInt();
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setInt('custom_render_width', width),
      prefs.setInt('custom_render_height', height),
    ]);
    state = state.copyWith(
      customRenderWidth: width,
      customRenderHeight: height,
    );
  }

  Future<void> setHostUiTheme(HostUiTheme v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('host_ui_theme', v.name);
    state = state.copyWith(hostUiTheme: v);
  }

  Future<void> setTranslation(TranslationSettings value) async {
    // 先更新内存态，避免多个输入框的异步持久化互相读到旧值并覆盖。
    state = state.copyWith(translation: value);
    _translationProviderConfigs[value.provider] =
        TranslationProviderConfig.fromSettings(value);
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setString('translation_mode', value.mode.name),
      prefs.setString('translation_provider', value.provider.name),
      prefs.setString('translation_endpoint', value.endpoint),
      prefs.setString('translation_model', value.model),
      prefs.setString('translation_source_language', value.sourceLanguage),
      prefs.setString('translation_target_language', value.targetLanguage),
      prefs.setString(_translationApiKey, value.apiKey),
      prefs.setString('translation_app_id', value.appId),
      prefs.setString('translation_app_secret', value.appSecret),
      prefs.setString(
        'translation_provider_configs',
        jsonEncode({
          for (final entry in _translationProviderConfigs.entries)
            entry.key.name: entry.value.toJson(),
        }),
      ),
    ]);
  }

  Future<void> selectTranslationProvider(TranslationProvider provider) async {
    final current = state.translation;
    if (current.provider == provider) return;
    _translationProviderConfigs[current.provider] =
        TranslationProviderConfig.fromSettings(current);
    final config =
        _translationProviderConfigs[provider] ??
        TranslationProviderConfig.defaults(provider);
    await setTranslation(
      current.copyWith(
        provider: provider,
        endpoint: config.endpoint,
        apiKey: config.apiKey,
        appId: config.appId,
        appSecret: config.appSecret,
        model: config.model,
      ),
    );
  }

  void _loadTranslationProviderConfigs(String? raw) {
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final provider in TranslationProvider.values) {
        final config = decoded[provider.name];
        if (config is Map) {
          _translationProviderConfigs[provider] =
              TranslationProviderConfig.fromJson(
                provider,
                config.map((key, value) => MapEntry(key.toString(), value)),
              );
        }
      }
    } on FormatException {
      Log.warn('[Settings] 忽略损坏的翻译服务配置');
    }
  }
}
