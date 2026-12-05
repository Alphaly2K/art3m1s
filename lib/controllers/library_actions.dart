import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../adaptive/dialogs.dart';
import '../adaptive/feedback.dart';
import '../adaptive/ps5_chrome.dart';
import 'ps5_game_sessions.dart';
import '../engine/backends/renpy/renpy_engine_runtime.dart';
import '../engine/backends/renpy/renpy_launcher.dart';
import '../engine/engine_runtime_factory.dart';
import '../models/game_engine.dart';
import '../models/game_entry.dart';
import '../models/input_gate.dart';
import '../navigation/player_page_route.dart';
import '../providers/library_provider.dart';
import '../providers/settings_provider.dart';
import '../screens/player_screen.dart';
import '../services/app_data_paths.dart';
import '../services/game_importer.dart';
import '../services/logger.dart';
import '../services/game_manifest.dart';
import '../engine/assets/project_cover_images.dart';
import '../services/vndb_service.dart';
import '../widgets/ps5_file_picker.dart';

/// 资料库的全部业务流程，三个壳共用；壳只负责入口控件的平台样式。
class LibraryActions {
  final BuildContext context;
  final WidgetRef ref;

  const LibraryActions(this.context, this.ref);

  // Library widgets can rebuild while launch is waiting on SDK or storage work.
  static final _playerLaunches = <NavigatorState>{};
  static final _latestBigScreenLaunch = Expando<Object>();
  static final _bigScreenExit = Object();

  // ── 添加入口 ──────────────────────────────────────────────

  /// 统一的导入流程:选择目录 → 探测 → 原地入库,全平台一致、不复制。
  /// Android 走原生 SAF 选择器并解析真实路径(需要「所有文件访问」授权);
  /// PS5 桌面壳走内置大屏文件浏览器,其它桌面壳沿用系统目录选择器;
  /// iOS 用 `scanIosAppFolder` 扫描 App 文件夹。
  ///
  /// 发现游戏入口后识别引擎。项目目录内的资源包随该游戏加载。
  Future<void> pickDirectory() async {
    final path = await _pickImportDirectory();
    if (path == null || !context.mounted) return;
    final games = _discoverGames(path);
    if (games.isEmpty) {
      notify(context, '所选目录中没有可识别的游戏项目');
      return;
    }
    if (games.length == 1) {
      await _addDiscoveredGame(games.single);
      return;
    }
    await _addDiscoveredGamesAutomatically(games);
  }

  /// 选一个导入目录。Android 上授权缺失时引导用户开启「所有文件访问」,
  /// URI 无法解析为真实路径时降级为手动输入;用户取消返回 null。
  Future<String?> _pickImportDirectory() async {
    if (!Platform.isAndroid) {
      if (usesPs5Chrome(context)) {
        return showPs5FilePicker(
          context,
          mode: Ps5FilePickerMode.directory,
          title: '选择游戏文件夹',
        );
      }
      return getDirectoryPath(confirmButtonText: '选择此目录');
    }
    try {
      return await GameImporter.pickGameDirectory();
    } on GameImportException catch (error) {
      if (!context.mounted) return null;
      if (error.message == 'needsAllFilesAccess') {
        await _promptAllFilesAccess();
        return null;
      }
      if (error.message == 'unresolved') {
        notify(context, '无法解析所选目录的路径,请手动输入目录');
        return _promptManualDirectoryPath();
      }
      notify(context, error.message);
      return null;
    }
  }

  Future<void> _promptAllFilesAccess() async {
    final confirmed = await showAdaptiveConfirm(
      context,
      title: '需要存储访问权限',
      message:
          '为了直接读取游戏目录而不复制文件,需要在系统设置中允许'
          '「所有文件访问」。授权后请重新选择游戏目录。',
      confirmLabel: '去授权',
    );
    if (confirmed) {
      await GameImporter.requestAllFilesAccess();
    }
  }

  Future<String?> _promptManualDirectoryPath() async {
    final controller = TextEditingController();
    final path = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        // 库页面可能运行在非 Material 壳下,自带浅色主题与文本方向。
        return Theme(
          data: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple),
            useMaterial3: true,
          ),
          child: AlertDialog(
            title: const Text('输入游戏目录路径'),
            content: TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '例如 /sdcard/Games/某游戏',
              ),
              onSubmitted: (value) =>
                  Navigator.of(dialogContext).pop(value.trim()),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () =>
                    Navigator.of(dialogContext).pop(controller.text.trim()),
                child: const Text('确定'),
              ),
            ],
          ),
        );
      },
    );
    if (path == null || path.isEmpty) return null;
    if (!Directory(path).existsSync()) {
      if (context.mounted) notify(context, '目录不存在: $path');
      return null;
    }
    return path;
  }

  Future<void> scanIosAppFolder() async {
    Log.info('[Library] 开始扫描 iOS App 游戏目录');
    final root = await GameImporter.prepareIosAppFolders();
    Log.info('[Library] 游戏目录已准备: ${root ?? 'unknown'}');
    final games = root == null
        ? const <DiscoveredGame>[]
        : _discoverGames('$root${Platform.pathSeparator}Games');
    Log.info('[Library] 扫描到 ${games.length} 个候选游戏');
    if (!context.mounted) return;

    if (games.isEmpty) {
      notify(context, '未发现游戏。请在 Files app 中把游戏放入 Art3m1s/Games');
      return;
    }

    await _addDiscoveredGamesAutomatically(games);
  }

  Future<bool> _addDiscoveredGame(DiscoveredGame game) {
    return _editAndAdd(
      game.name,
      game.path,
      game.isPfsArchive ? GameSource.pfsArchive : GameSource.directory,
    );
  }

  Future<int> _addDiscoveredGamesAutomatically(
    List<DiscoveredGame> games,
  ) async {
    final pending = <DiscoveredGame>[];
    for (final game in games) {
      if (_isAlreadyInLibrary(game.path)) continue;
      if (GameImporter.libraryContainsPath(
        pending.map((item) => item.path),
        game.path,
      )) {
        continue;
      }
      pending.add(game);
    }
    if (pending.isEmpty) {
      if (context.mounted) notify(context, '扫描到的游戏都已在资料库中');
      return 0;
    }

    var added = 0;
    for (var index = 0; index < pending.length; index++) {
      if (!context.mounted) return added;
      final game = pending[index];
      Log.info('[Library] 正在解析 ${index + 1}/${pending.length}: ${game.path}');
      notify(context, '正在添加 ${index + 1}/${pending.length}：${game.name}');
      if (await _addDiscoveredGameAutomatically(game)) added++;
    }
    if (context.mounted) {
      notify(context, '已添加 $added 个游戏');
    }
    return added;
  }

  Future<bool> _addDiscoveredGameAutomatically(DiscoveredGame game) async {
    final source = game.isPfsArchive
        ? GameSource.pfsArchive
        : GameSource.directory;
    final gameId = _gameIdForPath(game.path);
    final manifest = await GameManifest.loadForProject(game.path, source);
    final engine = _resolveProjectEngine(manifest, game.path, source);
    final metadata = await _resolveGameMetadata(
      game.name,
      game.path,
      source,
      manifest,
      engine,
    );
    if (metadata == null || !context.mounted) return false;

    final krkrEntryXp3 = engine == GameEngineKind.krkr
        ? await _chooseKrkrEntryXp3(game.path, manifest?.krkrEntryXp3 ?? '')
        : '';
    if (krkrEntryXp3 == null || !context.mounted) return false;

    await ref
        .read(libraryProvider.notifier)
        .add(
          GameEntry(
            id: gameId,
            name: game.name,
            path: game.path,
            source: source,
            engine: engine,
            addedAt: DateTime.now(),
            displayName: metadata.name == game.name ? null : metadata.name,
            translationEnabled: manifest?.translationEnabled ?? false,
            translationPatchPath: manifest?.translationPatchPath ?? '',
            environmentPatchEnabled: manifest?.environmentPatchEnabled ?? false,
            inputGate: manifest?.inputGate ?? InputGatePolicy.full,
            vndbId: metadata.vndbId ?? '',
            fontOverridePath: manifest?.fontOverride ?? '',
            reportedOs: manifest?.reportedOs ?? '',
            runtimePlatform:
                manifest?.runtimePlatform ??
                GameManifest.defaultRuntimePlatform,
            krkrEntryXp3: krkrEntryXp3,
            katzeScriptEncoding: manifest?.katzeScriptEncoding ?? '',
          ),
        );
    Log.info('已自动添加: ${metadata.name}');
    return true;
  }

  Future<bool> _editAndAdd(
    String defaultName,
    String path,
    GameSource source,
  ) async {
    if (_isAlreadyInLibrary(path)) {
      if (context.mounted) notify(context, '该游戏已在资料库中');
      return false;
    }
    final gameId = _gameIdForPath(path);
    notify(context, '正在读取游戏信息；VNDB 不可用时将离线继续…');
    final manifest = await GameManifest.loadForProject(path, source);
    final engine = _resolveProjectEngine(manifest, path, source);
    final metadata = await _resolveGameMetadata(
      defaultName,
      path,
      source,
      manifest,
      engine,
    );
    if (metadata == null || !context.mounted) return false;

    final result = await showGameEditDialog(
      context,
      title: '添加项目',
      engine: engine,
      initialName: metadata.name,
      coverSource: ProjectCoverImages(path, engine),
      initialTranslationEnabled: manifest?.translationEnabled ?? false,
      initialTranslationPatchPath: manifest?.translationPatchPath ?? '',
      initialEnvironmentPatchEnabled:
          manifest?.environmentPatchEnabled ?? false,
      initialInputGate: manifest?.inputGate ?? InputGatePolicy.full,
      initialRuntimePlatform:
          manifest?.runtimePlatform ?? GameManifest.defaultRuntimePlatform,
      initialKatzeScriptEncoding: manifest?.katzeScriptEncoding ?? '',
    );
    if (result == null || !context.mounted) return false;
    final krkrEntryXp3 = engine == GameEngineKind.krkr
        ? await _chooseKrkrEntryXp3(path, manifest?.krkrEntryXp3 ?? '')
        : '';
    if (krkrEntryXp3 == null || !context.mounted) return false;
    final String? coverPath;
    try {
      coverPath = await _saveCover(result, gameId);
    } on FileSystemException {
      if (context.mounted) notify(context, '无法保存封面');
      return false;
    }
    if (!context.mounted) return false;

    await ref
        .read(libraryProvider.notifier)
        .add(
          GameEntry(
            id: gameId,
            name: defaultName,
            path: path,
            source: source,
            engine: engine,
            addedAt: DateTime.now(),
            displayName: result.name.isNotEmpty ? result.name : null,
            coverPath: coverPath,
            translationEnabled: result.translationEnabled,
            translationPatchPath: result.translationPatchPath,
            environmentPatchEnabled: result.environmentPatchEnabled,
            inputGate: result.inputGate,
            vndbId: metadata.vndbId ?? '',
            fontOverridePath: manifest?.fontOverride ?? '',
            fontOverrideFilePath: result.fontOverrideFilePath,
            reportedOs: result.reportedOs.isNotEmpty
                ? result.reportedOs
                : manifest?.reportedOs ?? '',
            runtimePlatform: result.runtimePlatform,
            krkrEntryXp3: krkrEntryXp3,
            katzeScriptEncoding: result.katzeScriptEncoding,
          ),
        );
    Log.info('已添加: ${result.name.isNotEmpty ? result.name : defaultName}');
    return true;
  }

  Future<_ResolvedGameMetadata?> _resolveGameMetadata(
    String defaultName,
    String path,
    GameSource source,
    GameManifest? manifest,
    GameEngineKind engine,
  ) async {
    // 清单携带 vndbId 时精确查询；否则从语言表提取 gametitle，找不到时再
    // headless 运行到 caption。目录名常是罗马音缩写，会命中错误 VN；
    // 整个过程均为 best-effort。
    VndbGameInfo? info;
    if (manifest?.vndbId case final vndbId?) {
      info = await VndbService.lookupById(vndbId);
      if (!context.mounted) return null;
    }
    if (info == null) {
      final caption = await EngineRuntimeFactory.probeCaption(
        engine: engine,
        projectPath: path,
        isPfsArchive: source == GameSource.pfsArchive,
        platform:
            manifest?.runtimePlatform ?? GameManifest.defaultRuntimePlatform,
      );
      if (!context.mounted) return null;
      // caption 常是「脏」的（含汉化译名/版本号/补丁公告），lookupGame 会切段滤垃圾。
      final rawTitle = (caption != null && caption.trim().isNotEmpty)
          ? caption
          : defaultName;
      info = await VndbService.lookupGame(rawTitle);
      if (!context.mounted) return null;
    }
    return _ResolvedGameMetadata(
      info?.title ?? manifest?.name ?? defaultName,
      manifest?.vndbId,
    );
  }

  Future<String?> _saveCover(GameEditData data, String gameId) {
    final image = data.coverImage;
    return image == null
        ? AppDataPaths.importCover(data.coverPath, gameId)
        : AppDataPaths.saveCoverImage(image, gameId);
  }

  GameEngineKind _resolveProjectEngine(
    GameManifest? manifest,
    String path,
    GameSource source,
  ) => GameImporter.resolveProjectEngine(
    path,
    isArchive: source == GameSource.pfsArchive,
    declaredEngine: manifest?.engine,
  );

  List<DiscoveredGame> _discoverGames(String path) {
    final probe = GameImporter.probeGameFolder(path);
    return [
      for (final project in probe.projects)
        DiscoveredGame(
          name: _directoryDisplayName(project),
          path: project,
          source: GameSource.directory.name,
        ),
      for (final archive in probe.pfsArchives)
        DiscoveredGame(
          name: _pfsDisplayName(archive),
          path: archive,
          source: GameSource.pfsArchive.name,
        ),
    ];
  }

  String _pfsDisplayName(String path) => path
      .split(Platform.pathSeparator)
      .last
      .replaceAll(RegExp(r'\.pfs$', caseSensitive: false), '');

  String _directoryDisplayName(String path) {
    final segments = Directory(path).uri.pathSegments;
    final name = segments.lastWhere(
      (part) => part.isNotEmpty,
      orElse: () => path,
    );
    return name.replaceFirst(RegExp(r'\.app$', caseSensitive: false), '');
  }

  String _gameIdForPath(String path) {
    final library = ref.read(libraryProvider);
    for (final game in library) {
      if (GameImporter.isSameLibraryPath(game.path, path)) return game.id;
    }
    final existing = library.map((game) => game.id).toSet();
    final random = Random.secure();
    while (true) {
      final id = List.generate(
        8,
        (_) => random.nextInt(16).toRadixString(16),
      ).join();
      if (!existing.contains(id)) return id;
    }
  }

  // ── 条目操作 ──────────────────────────────────────────────

  Future<void> editGame(GameEntry entry) async {
    final configured = await GameManifest.loadEntrySettings(entry);
    if (!context.mounted) return;
    final result = await showGameEditDialog(
      context,
      title: '编辑项目',
      engine: configured.engine,
      coverSource: ProjectCoverImages(configured.path, configured.engine),
      initialName: configured.displayNameOrName,
      initialCoverPath: configured.coverPath,
      initialTranslationEnabled: configured.translationEnabled,
      initialTranslationPatchPath: configured.translationPatchPath,
      initialEnvironmentPatchEnabled: configured.environmentPatchEnabled,
      initialInputGate: configured.inputGate,
      initialFontOverrideFilePath: configured.fontOverrideFilePath,
      initialReportedOs: configured.reportedOs,
      initialRuntimePlatform: configured.runtimePlatform,
      initialKatzeScriptEncoding: configured.katzeScriptEncoding,
    );
    if (result == null || !context.mounted) return;
    final krkrEntryXp3 = configured.engine == GameEngineKind.krkr
        ? await _chooseKrkrEntryXp3(
            configured.path,
            configured.krkrEntryXp3,
            forceChoice: true,
          )
        : configured.krkrEntryXp3;
    if (krkrEntryXp3 == null || !context.mounted) return;
    final String? coverPath;
    try {
      coverPath = await _saveCover(result, entry.id);
    } on FileSystemException {
      if (context.mounted) notify(context, '无法保存封面');
      return;
    }
    if (!context.mounted) return;

    await ref
        .read(libraryProvider.notifier)
        .update(
          entry.path,
          displayName: result.name.isNotEmpty ? result.name : null,
          coverPath: coverPath,
          clearCover: coverPath == null,
          translationEnabled: result.translationEnabled,
          translationPatchPath: result.translationPatchPath,
          environmentPatchEnabled: result.environmentPatchEnabled,
          inputGate: result.inputGate,
          fontOverrideFilePath: result.fontOverrideFilePath,
          reportedOs: result.reportedOs,
          runtimePlatform: result.runtimePlatform,
          katzeScriptEncoding: configured.engine == GameEngineKind.katze
              ? result.katzeScriptEncoding
              : null,
          krkrEntryXp3: krkrEntryXp3,
        );
  }

  /// 只展示游戏根目录的 XP3，不把 sys 内的资源包列作启动候选。
  Future<String?> _chooseKrkrEntryXp3(
    String root,
    String current, {
    bool forceChoice = false,
  }) async {
    final List<String> candidates;
    try {
      candidates =
          Directory(root)
              .listSync(followLinks: false)
              .whereType<File>()
              .map((file) => file.path.split(Platform.pathSeparator).last)
              .where((name) => name.toLowerCase().endsWith('.xp3'))
              .toList()
            ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    } on FileSystemException catch (error) {
      Log.warn('[Library] KRKR 入口列表读取失败 ($root): $error');
      if (context.mounted) notify(context, '无法读取 KRKR 游戏目录');
      return null;
    }
    if (candidates.isEmpty) return '';
    if (candidates.length == 1) return candidates.single;
    if (!forceChoice && candidates.contains(current)) return current;
    if (!context.mounted) return null;
    if (usesPs5Chrome(context)) {
      return showPs5OptionPicker<String>(
        context,
        title: '选择 KRKR 启动 XP3',
        selected: candidates.contains(current) ? current : candidates.first,
        options: [
          for (final name in candidates)
            (value: name, label: name, caption: null),
        ],
      );
    }
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => Theme(
        data: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple),
          useMaterial3: true,
        ),
        child: AlertDialog(
          title: const Text('选择 KRKR 启动 XP3'),
          content: SizedBox(
            width: 460,
            height: min(360.0, candidates.length * 56.0),
            child: ListView.builder(
              itemCount: candidates.length,
              itemBuilder: (itemContext, index) {
                final name = candidates[index];
                return ListTile(
                  title: Text(name),
                  leading: Icon(
                    name == current
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                  ),
                  onTap: () => Navigator.of(dialogContext).pop(name),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }

  bool _isAlreadyInLibrary(String path) {
    return GameImporter.libraryContainsPath(
      ref.read(libraryProvider).map((entry) => entry.path),
      path,
    );
  }

  Future<void> confirmDelete(GameEntry entry) async {
    // 原位导入的目录是用户文件,移除库条目不删除;只有早期 Android
    // 沙箱内的遗留导入副本会随条目一起清理(见 LibraryNotifier.remove)。
    final message =
        '确定从库中移除「${entry.displayNameOrName}」吗？'
        '游戏目录本身不会被删除。';
    final confirmed = await showAdaptiveConfirm(
      context,
      title: '移除项目',
      message: message,
      confirmLabel: '移除',
      destructive: true,
    );
    if (confirmed && context.mounted) {
      await ref.read(libraryProvider.notifier).remove(entry.path);
    }
  }

  static Future<bool> exitBigScreen(
    BuildContext context,
    Future<bool> Function() exit,
  ) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    if (identical(_latestBigScreenLaunch[navigator], _bigScreenExit)) {
      return false;
    }
    _latestBigScreenLaunch[navigator] = _bigScreenExit;
    var exited = false;
    try {
      exited = await exit();
      return exited;
    } finally {
      // A successful exit leaves the old navigator mounted during the animation.
      if (!exited) _latestBigScreenLaunch[navigator] = null;
    }
  }

  void launch(GameEntry entry) {
    unawaited(_launch(entry));
  }

  Future<void> _launch(GameEntry entry) async {
    if (!context.mounted) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    if (Ps5GameSessionScope.maybeOf(context) != null) {
      if (identical(_latestBigScreenLaunch[navigator], _bigScreenExit)) return;
      final request = _latestBigScreenLaunch[navigator] = Object();
      await _prepareAndLaunch(
        entry,
        () => identical(_latestBigScreenLaunch[navigator], request),
      );
      return;
    }
    if (!_playerLaunches.add(navigator)) return;
    try {
      await _prepareAndLaunch(entry, () => true);
    } finally {
      _playerLaunches.remove(navigator);
    }
  }

  Future<void> _prepareAndLaunch(
    GameEntry entry,
    bool Function() isLatest,
  ) async {
    final ps5BigScreen = usesPs5Chrome(context);
    // Manifest 是每个游戏的权威配置源；每次创建宿主前重新读取，外部编辑
    // 或跨启动修改都能立即生效，不再依赖 GameEntry 的旧缓存。
    var configured = await GameManifest.loadEntrySettings(entry);
    if (!context.mounted || !isLatest()) return;
    if (configured.engine == GameEngineKind.renpy) {
      if (!await _prepareRenpy(configured, isLatest) ||
          !context.mounted ||
          !isLatest()) {
        return;
      }
    }
    if (configured.engine == GameEngineKind.krkr) {
      final selected = await _chooseKrkrEntryXp3(
        configured.path,
        configured.krkrEntryXp3,
      );
      if (selected == null || !context.mounted || !isLatest()) return;
      if (selected != configured.krkrEntryXp3) {
        await ref
            .read(libraryProvider.notifier)
            .update(configured.path, krkrEntryXp3: selected);
        configured = configured.copyWith(krkrEntryXp3: selected);
      }
    }
    if (Platform.isMacOS && configured.engine == GameEngineKind.art3m1s) {
      await ref.read(settingsProvider.notifier).ready;
    }
    if (!context.mounted || !isLatest()) return;
    await ref.read(libraryProvider.notifier).markPlayed(configured);
    if (!context.mounted || !isLatest()) return;
    final sessionHost = Ps5GameSessionScope.maybeOf(context);
    if (sessionHost != null) {
      sessionHost.activate(configured);
      return;
    }
    final route = PlayerPageRoute<void>(
      builder: (_) => wrapPlayerRoute(
        PlayerScreen(
          gameId: configured.id,
          title: configured.displayNameOrName,
          projectPath: configured.path,
          source: configured.source,
          engine: configured.engine,
          translationEnabled: configured.translationEnabled,
          translationPatchPath: configured.translationPatchPath,
          environmentPatchEnabled: configured.environmentPatchEnabled,
          ps5BigScreen: ps5BigScreen,
          addedAt: configured.addedAt,
          lastPlayedAt: configured.lastPlayedAt,
          screenshotPath: configured.screenshotPath,
          inputGate: configured.inputGate,
          fontOverridePath: configured.fontOverridePath,
          fontOverrideFilePath: configured.fontOverrideFilePath,
          reportedOs: configured.reportedOs,
          runtimePlatform: configured.runtimePlatform,
          krkrEntryXp3: configured.krkrEntryXp3,
          katzeScriptEncoding: configured.katzeScriptEncoding,
          manifestPath: configured.manifestPath,
        ),
      ),
    );
    unawaited(Navigator.of(context, rootNavigator: true).push(route));
    await route.completed;
  }

  Future<bool> _prepareRenpy(GameEntry entry, bool Function() isLatest) async {
    const key = RenpyEngineRuntime.sdkPreferenceKey;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!context.mounted || !isLatest()) return false;
      try {
        await RenpyLauncher.embeddedCommand(
          entry.path,
          preferences.getString(key),
        );
      } on RenpySdkRequired catch (error) {
        if (!context.mounted || !isLatest()) return false;
        final configure = await showAdaptiveConfirm(
          context,
          title: 'Ren’Py SDK',
          message: error.message,
          confirmLabel: '选择 SDK 目录',
        );
        if (!context.mounted || !isLatest()) return false;
        if (!configure) {
          if (!await RenpyLauncher.canLaunchPackaged(entry.path) ||
              !context.mounted ||
              !isLatest()) {
            return false;
          }
          final external = await showAdaptiveConfirm(
            context,
            title: 'Ren’Py 游戏',
            message: entry.translationEnabled
                ? '独立窗口运行时无法使用启动器翻译。'
                : '使用游戏自带的运行时在独立窗口打开。',
            confirmLabel: '在独立窗口打开',
          );
          if (external && context.mounted && isLatest()) {
            await RenpyLauncher.launch(entry.path);
            if (context.mounted && isLatest()) {
              await ref.read(libraryProvider.notifier).markPlayed(entry);
            }
          }
          return false;
        }
        final sdkPath = usesPs5Chrome(context)
            ? await showPs5FilePicker(
                context,
                mode: Ps5FilePickerMode.directory,
                title: '选择 Ren’Py SDK 目录',
              )
            : await getDirectoryPath(confirmButtonText: '选择 SDK 目录');
        if (sdkPath == null || !context.mounted || !isLatest()) return false;
        await RenpyLauncher.embeddedCommand(entry.path, sdkPath);
        if (!context.mounted || !isLatest()) return false;
        await preferences.setString(key, sdkPath);
      }
    } on RenpyLaunchException catch (error) {
      if (context.mounted && isLatest()) notify(context, error.message);
      return false;
    } on ProcessException catch (error) {
      Log.warn('[Ren’Py] 启动失败 $error');
      if (context.mounted && isLatest()) {
        notify(context, '无法启动 Ren’Py，请检查该游戏的启动程序。');
      }
      return false;
    } on FileSystemException catch (error) {
      Log.warn('[Ren’Py] 无法访问游戏目录 $error');
      if (context.mounted && isLatest()) notify(context, '无法读取 Ren’Py 游戏目录。');
      return false;
    }
    return true;
  }
}

class _ResolvedGameMetadata {
  const _ResolvedGameMetadata(this.name, this.vndbId);

  final String name;
  final String? vndbId;
}

/// 玩家页面是 Material 组件树（Scaffold/对话框）。
/// 在 MacosApp / CupertinoApp / FluentApp 壳下推入时需自带 Theme，
/// 不再包裹路由局部的 ScaffoldMessenger，以免退出播放器时销毁失败提示。
Widget wrapPlayerRoute(Widget player) {
  if (!Platform.isMacOS && !Platform.isIOS && !Platform.isWindows) {
    return player;
  }
  return Theme(
    data: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.deepPurple,
        brightness: Brightness.dark,
      ),
      useMaterial3: true,
    ),
    child: player,
  );
}
