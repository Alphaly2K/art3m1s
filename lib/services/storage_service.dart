import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/game_engine.dart';
import '../models/game_entry.dart';
import 'app_data_paths.dart';
import 'game_importer.dart';

class StorageService {
  static const _libraryKey = 'game_library';
  static StorageService? _instance;
  SharedPreferences? _prefs;

  StorageService._();

  static StorageService get instance {
    _instance ??= StorageService._();
    return _instance!;
  }

  static Future<void> ensureInitialized() async {
    if (instance._prefs != null) return;
    instance._prefs = await SharedPreferences.getInstance();
    await instance._migrateLibraryIds();
    try {
      await instance._migrateManagedCoverPaths();
    } catch (_) {
      // 封面归档是兼容迁移，平台目录暂不可用时保留原路径，不阻断资料库加载。
    }
  }

  Future<void> _migrateManagedCoverPaths() async {
    final library = getLibrary();
    var changed = false;
    for (var index = 0; index < library.length; index++) {
      final entry = library[index];
      final coverPath = await AppDataPaths.importCover(
        entry.coverPath,
        entry.id,
      );
      if (coverPath == entry.coverPath) continue;
      library[index] = entry.copyWith(coverPath: coverPath);
      changed = true;
    }
    if (changed) await _saveLibrary(library);
  }

  /// 旧版条目没有独立 ID。无 basename 冲突时沿用旧存档目录；冲突项才按
  /// 完整路径分配隔离 ID。迁移结果立即写回，后续不再受映射规则变化影响。
  Future<void> _migrateLibraryIds() async {
    final raw = _prefs?.getString(_libraryKey);
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      final needsMigration = decoded.any(
        (entry) =>
            entry is Map &&
            (entry['id'] == null || entry['id'].toString().trim().isEmpty),
      );
      if (!needsMigration) return;
      final entries = <Map<String, dynamic>>[];
      for (final row in decoded) {
        try {
          final entry = Map<String, dynamic>.from(row as Map);
          GameEntry.fromJson(entry);
          entries.add(entry);
        } catch (_) {
          _preserveRecoveryData(raw);
        }
      }
      final legacyIdCounts = <String, int>{};
      for (final entry in entries) {
        final path = entry['path'] as String;
        final legacyId = GameEntry.legacySaveIdForPath(path);
        legacyIdCounts[legacyId] = (legacyIdCounts[legacyId] ?? 0) + 1;
      }
      final library = entries.map((entry) {
        final persistedId = entry['id']?.toString().trim() ?? '';
        if (persistedId.isEmpty) {
          final path = entry['path'] as String;
          final legacyId = GameEntry.legacySaveIdForPath(path);
          entry['id'] = legacyIdCounts[legacyId] == 1
              ? legacyId
              : GameEntry.legacyIdForPath(path);
        }
        return GameEntry.fromJson(entry);
      }).toList();
      await _saveLibrary(library);
    } catch (_) {
      // 保持 getLibrary 的既有兼容行为：损坏数据由读取端返回空库，不在迁移时覆盖。
    }
  }

  List<GameEntry> getLibrary() {
    final json = _prefs?.getString(_libraryKey);
    if (json == null) return [];

    try {
      final list = jsonDecode(json) as List<dynamic>;
      final library = <GameEntry>[];
      for (final row in list) {
        try {
          library.add(GameEntry.fromJson(row as Map<String, dynamic>));
        } catch (_) {
          // Preserve the original data before a later edit saves recovered rows.
          _preserveRecoveryData(json);
        }
      }
      return library;
    } catch (_) {
      _preserveRecoveryData(json);
      return [];
    }
  }

  void _preserveRecoveryData(String raw) {
    if (_prefs?.getString('game_library_recovery') == raw) return;
    _prefs?.setString('game_library_recovery', raw);
  }

  Future<void> addToLibrary(GameEntry entry) async {
    final library = getLibrary();
    library.removeWhere(
      (g) => GameImporter.isSameLibraryPath(g.path, entry.path),
    );
    library.add(entry);
    await _saveLibrary(library);
  }

  Future<void> removeFromLibrary(String path) async {
    final library = getLibrary();
    library.removeWhere((g) => GameImporter.isSameLibraryPath(g.path, path));
    await _saveLibrary(library);
  }

  Future<void> updateLastPlayed(String path, {GameEngineKind? engine}) async {
    final library = getLibrary();
    final index = library.indexWhere(
      (g) => GameImporter.isSameLibraryPath(g.path, path),
    );
    if (index >= 0) {
      library[index] = library[index].copyWith(
        lastPlayedAt: DateTime.now(),
        engine: engine,
      );
      await _saveLibrary(library);
    }
  }

  bool isInLibrary(String path) {
    return GameImporter.libraryContainsPath(
      getLibrary().map((g) => g.path),
      path,
    );
  }

  Future<void> saveLibrary(List<GameEntry> library) async {
    await _saveLibrary(library);
  }

  Future<void> _saveLibrary(List<GameEntry> library) async {
    final json = jsonEncode(library.map((g) => g.toJson()).toList());
    await _prefs?.setString(_libraryKey, json);
  }
}
