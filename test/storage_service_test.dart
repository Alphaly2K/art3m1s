import 'dart:convert';
import 'dart:io';

import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/providers/library_provider.dart';
import 'package:art3m1s/services/game_manifest.dart';
import 'package:art3m1s/services/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'recovers valid records without losing legacy save IDs or damaged data',
    () async {
      final valid = GameEntry(
        name: 'Old game',
        path: '/games/old',
        source: GameSource.directory,
        addedAt: DateTime(2026),
      ).toJson()..remove('id');
      final raw = jsonEncode([
        valid,
        {'name': 'Broken'},
      ]);
      SharedPreferences.setMockInitialValues({'game_library': raw});
      await StorageService.ensureInitialized();
      final library = StorageService.instance.getLibrary();
      expect(library, hasLength(1));
      expect(library.single.id, GameEntry.legacySaveIdForPath('/games/old'));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('game_library_recovery'), raw);
      await StorageService.instance.updateLastPlayed(
        '/games/old/',
        engine: GameEngineKind.sena,
      );
      final played = StorageService.instance.getLibrary().single;
      expect(played.lastPlayedAt, isNotNull);
      expect(played.engine, GameEngineKind.sena);
      expect(played.id, library.single.id);
    },
  );
  test('Ren’Py library edits do not write into a game bundle', () async {
    final root = Directory.systemTemp.createTempSync('art3m1s_renpy_library_');
    addTearDown(() => root.deleteSync(recursive: true));
    final app = Directory.fromUri(root.uri.resolve('Story.app/'))..createSync();
    await StorageService.ensureInitialized();
    final library = LibraryNotifier(StorageService.instance);
    addTearDown(library.dispose);
    await library.add(
      GameEntry(
        id: 'renpy-entry',
        name: 'Story',
        path: app.path,
        engine: GameEngineKind.renpy,
        source: GameSource.directory,
        addedAt: DateTime(2026),
      ),
    );
    await library.update(
      app.path,
      displayName: 'Renamed Story',
      translationEnabled: true,
      translationPatchPath: 'translation.json',
    );
    expect(app.listSync(), isEmpty);
    final saved = StorageService.instance.getLibrary().singleWhere(
      (entry) => entry.id == 'renpy-entry',
    );
    final settings = await GameManifest.loadEntrySettings(saved);
    expect(settings.displayNameOrName, 'Renamed Story');
    expect(settings.translationEnabled, isTrue);
    expect(settings.translationPatchPath, 'translation.json');
  });
}
