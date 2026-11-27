import 'dart:convert';
import 'dart:io';

import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/models/game_entry.dart';
import 'package:art3m1s/models/input_gate.dart';
import 'package:art3m1s/services/game_importer.dart';
import 'package:art3m1s/services/game_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final (kind, markers) in [
    (GameEngineKind.siglus, ['Scene.pck', 'Gameexe.ini']),
    (GameEngineKind.sena, ['Data.PAC', 'PAL.DLL', 'SYSTEM.INI']),
  ]) {
    test(
      '${kind.name} markers override a legacy Artemis manifest on import and launch',
      () async {
        final root = Directory.systemTemp.createTempSync('art3m1s_manifest_');
        addTearDown(() => root.deleteSync(recursive: true));
        for (final marker in markers) {
          File.fromUri(root.uri.resolve(marker)).writeAsBytesSync([1]);
        }
        File.fromUri(root.uri.resolve('art3m1s.json')).writeAsStringSync(
          '{"engine":"art3m1s","name":"Localized title","translationEnabled":true}',
        );
        final manifest = await GameManifest.loadForProject(
          root.path,
          GameSource.directory,
        );
        expect(manifest?.engine, GameEngineKind.art3m1s);
        expect(
          GameImporter.resolveProjectEngine(
            root.path,
            isArchive: false,
            declaredEngine: manifest?.engine,
          ),
          kind,
        );
        final entry = GameEntry(
          id: 'saved-entry',
          name: 'Original title',
          path: root.path,
          source: GameSource.directory,
          engine: GameEngineKind.art3m1s,
          addedAt: DateTime(2026),
        );
        final loaded = await GameManifest.loadEntrySettings(entry);
        expect(loaded.engine, kind);
        expect(loaded.id, entry.id);
        expect(loaded.displayName, 'Localized title');
        if (kind == GameEngineKind.siglus) {
          expect(loaded.translationEnabled, isTrue);
        }
      },
    );
  }

  test('CatSystem2 script encoding survives library and manifest writes', () {
    final entry = GameEntry(
      name: 'CatSystem2',
      path: '/games/katze',
      source: GameSource.directory,
      engine: GameEngineKind.katze,
      addedAt: DateTime(2026),
    );
    final manifest = GameManifest.fromJson({
      'engine': 'katze',
      'katzeScriptEncoding': 'GBK',
    });
    final saved = GameEntry.fromJson(manifest.applyTo(entry).toJson());
    expect(saved.katzeScriptEncoding, 'GBK');
    // A library edit must work when an older manifest could not be updated.
    final edited = GameEntry.fromJson(
      saved.copyWith(katzeScriptEncoding: 'CP932').toJson(),
    );
    expect(manifest.applyTo(edited).katzeScriptEncoding, 'CP932');
    expect(
      GameManifest.fromGameEntry(saved).toJson()['katzeScriptEncoding'],
      'GBK',
    );
    expect(
      GameManifest.fromGameEntry(
        saved.copyWith(engine: GameEngineKind.siglus),
      ).toJson(),
      isNot(contains('katzeScriptEncoding')),
    );
  });

  test('CatSystem2 translation settings round trip through the manifest', () {
    final entry = GameEntry(
      name: 'CatSystem2',
      path: '/games/katze',
      source: GameSource.directory,
      engine: GameEngineKind.katze,
      addedAt: DateTime(2026),
    );
    final manifest = GameManifest.fromJson({
      'engine': 'katze',
      'translationEnabled': true,
      'translationPatchPath': 'translation.json',
    });
    final saved = manifest.applyTo(entry);
    expect(saved.translationEnabled, isTrue);
    expect(saved.translationPatchPath, 'translation.json');
    final serialized = GameManifest.fromGameEntry(saved).toJson();
    expect(serialized['translationEnabled'], isTrue);
    expect(serialized['translationPatchPath'], 'translation.json');
  });

  test('KRKR 启动 XP3 在资料库和游戏清单中保持一致', () {
    final entry = GameEntry(
      name: 'Kirikiri',
      path: '/games/krkr',
      source: GameSource.directory,
      engine: GameEngineKind.krkr,
      addedAt: DateTime(2026),
      krkrEntryXp3: '启动游戏.xp3',
    );
    final restored = GameEntry.fromJson(entry.toJson());
    final manifest = GameManifest.fromGameEntry(restored);
    expect(restored.krkrEntryXp3, '启动游戏.xp3');
    expect(manifest.toJson()['krkrEntryXp3'], '启动游戏.xp3');
    expect(
      GameManifest.fromJson(
        manifest.toJson(),
      ).applyTo(entry.copyWith(krkrEntryXp3: '')).krkrEntryXp3,
      '启动游戏.xp3',
    );
  });

  group('GameManifest.parse', () {
    test('parses a full manifest', () {
      final manifest = GameManifest.parse(
        utf8.encode(
          jsonEncode({
            'name': 'NekoMiko',
            'vndbId': 'v23658',
            'engine': 'rfvp',
            'translationEnabled': true,
            'translationPatchPath': 'patch/zh.json',
            'environmentPatchEnabled': true,
            'fontOverride': 'font/cjk.ttf',
            'reportedOs': 'ps4',
            'inputGate': {
              'keyboard': false,
              'blockedKeys': [27],
            },
          }),
        ),
      )!;
      expect(manifest.name, 'NekoMiko');
      expect(manifest.vndbId, 'v23658');
      expect(manifest.engine, GameEngineKind.rfvp);
      expect(manifest.translationEnabled, isTrue);
      expect(manifest.translationPatchPath, 'patch/zh.json');
      expect(manifest.environmentPatchEnabled, isTrue);
      expect(manifest.fontOverride, 'font/cjk.ttf');
      expect(manifest.reportedOs, 'ps4');
      expect(manifest.inputGate!.keyboard, isFalse);
      expect(manifest.inputGate!.blockedKeys, {27});
      // 清单里的门控 JSON 缺省字段保持全放行默认。
      expect(manifest.inputGate!.touch, isTrue);
    });

    test('missing fields stay null so callers can fall back', () {
      final manifest = GameManifest.parse(utf8.encode('{}'))!;
      expect(manifest.name, isNull);
      expect(manifest.vndbId, isNull);
      expect(manifest.translationEnabled, isNull);
      expect(manifest.fontOverride, isNull);
      expect(manifest.inputGate, isNull);
    });

    test('rejects non-object and malformed json', () {
      expect(GameManifest.parse(utf8.encode('[]')), isNull);
      expect(GameManifest.parse(utf8.encode('not json')), isNull);
      expect(GameManifest.parse(utf8.encode('')), isNull);
    });

    test('wrong-typed fields degrade to null instead of crashing', () {
      final manifest = GameManifest.parse(
        utf8.encode(
          jsonEncode({
            'name': 42,
            'translationEnabled': 'yes',
            'inputGate': 'keyboard:false',
          }),
        ),
      )!;
      expect(manifest.name, '42'); // 数字名转字符串是善意行为
      expect(manifest.translationEnabled, isNull);
      expect(manifest.inputGate, isNull);
    });
  });

  group('GameManifest.selectManifestPath', () {
    test('accepts root and one level deep, case-insensitive', () {
      expect(GameManifest.selectManifestPath(['art3m1s.json']), 'art3m1s.json');
      expect(
        GameManifest.selectManifestPath(['patch/Art3M1S.JSON']),
        'patch/Art3M1S.JSON',
      );
    });

    test('ignores files deeper than two levels', () {
      expect(GameManifest.selectManifestPath(['a/b/art3m1s.json']), isNull);
      expect(
        GameManifest.selectManifestPath(['a/b/c/art3m1s.json', 'x.json']),
        isNull,
      );
    });

    test('prefers root manifests and tolerates windows separators', () {
      expect(
        GameManifest.selectManifestPath(['sub/art3m1s.json', 'art3m1s.json']),
        'art3m1s.json',
      );
      expect(
        GameManifest.selectManifestPath([r'patch\art3m1s.json']),
        'patch/art3m1s.json',
      );
    });
  });

  group('GameManifest.discover (directory)', () {
    test('finds a manifest one level below the root', () async {
      final dir = await Directory.systemTemp.createTemp('manifest_test');
      try {
        final sub = Directory('${dir.path}/patch')..createSync();
        File('${sub.path}/art3m1s.json').writeAsStringSync(
          jsonEncode({'name': '测试游戏', 'environmentPatchEnabled': true}),
        );
        final manifest = await GameManifest.discover(
          dir.path,
          GameSource.directory,
        );
        expect(manifest, isNotNull);
        expect(manifest!.name, '测试游戏');
        expect(manifest.environmentPatchEnabled, isTrue);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('ignores manifests two levels below the root', () async {
      final dir = await Directory.systemTemp.createTemp('manifest_test');
      try {
        final deep = Directory('${dir.path}/a/b')..createSync(recursive: true);
        File(
          '${deep.path}/art3m1s.json',
        ).writeAsStringSync(jsonEncode({'name': '太深'}));
        final manifest = await GameManifest.discover(
          dir.path,
          GameSource.directory,
        );
        expect(manifest, isNull);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('returns null for directories without a manifest', () async {
      final dir = await Directory.systemTemp.createTemp('manifest_test');
      try {
        File('${dir.path}/system.ini').writeAsStringSync('[System]\n');
        expect(
          await GameManifest.discover(dir.path, GameSource.directory),
          isNull,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('GameManifest.readGameFile', () {
    test('reads a file inside the game directory', () async {
      final dir = await Directory.systemTemp.createTemp('manifest_test');
      try {
        File('${dir.path}/font.ttf').writeAsBytesSync([1, 2, 3]);
        final bytes = await GameManifest.readGameFile(
          dir.path,
          GameSource.directory,
          'font.ttf',
        );
        expect(bytes, [1, 2, 3]);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('rejects path traversal outside the game directory', () async {
      final dir = await Directory.systemTemp.createTemp('manifest_test');
      try {
        expect(
          await GameManifest.readGameFile(
            dir.path,
            GameSource.directory,
            '../../etc/passwd',
          ),
          isNull,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test(
      'rejects symbolic links escaping the game directory',
      () async {
        final temporary = Directory.systemTemp.createTempSync(
          'manifest_links_',
        );
        addTearDown(() => temporary.deleteSync(recursive: true));
        final game = Directory('${temporary.path}/game')..createSync();
        final outside = File('${temporary.path}/outside.ttf')
          ..writeAsBytesSync([7]);
        Link('${game.path}/font.ttf').createSync(outside.path);
        expect(
          await GameManifest.readGameFile(
            game.path,
            GameSource.directory,
            'font.ttf',
          ),
          isNull,
        );
      },
      skip: Platform.isWindows
          ? 'Symbolic links require developer mode'
          : false,
    );

    test('returns null for missing files', () async {
      final dir = await Directory.systemTemp.createTemp('manifest_test');
      try {
        expect(
          await GameManifest.readGameFile(
            dir.path,
            GameSource.directory,
            'nope.ttf',
          ),
          isNull,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('GameEntry manifest fields', () {
    test('vndbId and fontOverridePath round trip through json', () {
      final entry = GameEntry(
        name: 'n',
        path: '/tmp/g',
        source: GameSource.directory,
        addedAt: DateTime(2026),
        vndbId: 'v23658',
        fontOverridePath: 'font/cjk.ttf',
        reportedOs: 'switch',
        engine: GameEngineKind.rfvp,
        inputGate: InputGatePolicy.touchOnly,
      );
      final restored = GameEntry.fromJson(entry.toJson());
      expect(restored.vndbId, 'v23658');
      expect(restored.fontOverridePath, 'font/cjk.ttf');
      expect(restored.reportedOs, 'switch');
      expect(restored.engine, GameEngineKind.rfvp);
      expect(restored.inputGate.knownProfile, InputGateProfile.touchOnly);
    });

    test('old library json without manifest fields decodes to defaults', () {
      final entry = GameEntry.fromJson({
        'name': 'n',
        'path': '/tmp/g',
        'source': 'directory',
        'addedAt': '2026-01-01T00:00:00.000',
      });
      expect(entry.vndbId, '');
      expect(entry.fontOverridePath, '');
      expect(entry.inputGate.isFull, isTrue);
    });

    test(
      'uses a direct directory manifest as the authoritative settings file',
      () async {
        final dir = await Directory.systemTemp.createTemp('manifest_test');
        try {
          final entry = GameEntry(
            name: 'n',
            path: dir.path,
            source: GameSource.directory,
            addedAt: DateTime(2026),
            displayName: '显示名',
            translationEnabled: true,
            translationPatchPath: 'patch/zh.json',
            reportedOs: 'switch',
            runtimePlatform: 'IOS',
          );
          final path = await GameManifest.writeForProject(
            dir.path,
            GameSource.directory,
            GameManifest.fromGameEntry(entry),
          );

          expect(path, '${dir.path}/art3m1s.json');
          final loaded = await GameManifest.loadEntrySettings(
            entry.copyWith(manifestPath: path, runtimePlatform: 'WINDOWS'),
          );
          expect(loaded.displayName, '显示名');
          expect(loaded.translationEnabled, isTrue);
          expect(loaded.translationPatchPath, 'patch/zh.json');
          expect(loaded.reportedOs, 'switch');
          expect(loaded.runtimePlatform, 'IOS');
          expect(loaded.manifestPath, path);
        } finally {
          await dir.delete(recursive: true);
        }
      },
    );

    test('stores PFS settings in a sidecar manifest', () {
      expect(
        GameManifest.manifestPathFor('/games/root.pfs', GameSource.pfsArchive),
        '/games/root.pfs.art3m1s.json',
      );
    });
  });

  group('per-engine field filtering', () {
    test('siglus manifest stores only supported settings', () {
      final json = GameManifest(
        name: 'Siglus Game',
        engine: GameEngineKind.siglus,
        translationEnabled: true,
        translationPatchPath: 'dialogue.json',
        environmentPatchEnabled: true,
        inputGate: InputGatePolicy.touchOnly,
      ).toJson();
      expect(json['engine'], 'siglus');
      expect(json.containsKey('inputGate'), isTrue);
      expect(json['translationEnabled'], isTrue);
      expect(json['translationPatchPath'], 'dialogue.json');
      expect(json.containsKey('environmentPatchEnabled'), isFalse);
    });

    test('rfvp manifest omits Artemis-only keys when serialized', () {
      final manifest = GameManifest(
        name: 'FVP Game',
        vndbId: 'v1',
        engine: GameEngineKind.rfvp,
        translationEnabled: true,
        environmentPatchEnabled: true,
        fontOverride: 'font/x.ttf',
        reportedOs: 'ps4',
        runtimePlatform: 'ANDROID',
        inputGate: InputGatePolicy.touchOnly,
      );
      final json = manifest.toJson();
      expect(json['engine'], 'rfvp');
      expect(json['name'], 'FVP Game');
      expect(json['vndbId'], 'v1');
      // RFVP 支持翻译(预留)、字体覆盖与输入门控。
      expect(json['translationEnabled'], isTrue);
      expect(json['fontOverride'], 'font/x.ttf');
      expect(json.containsKey('inputGate'), isTrue);
      // Artemis 专属键不写入。
      expect(json.containsKey('environmentPatchEnabled'), isFalse);
      expect(json.containsKey('reportedOs'), isFalse);
      expect(json.containsKey('runtimePlatform'), isFalse);
    });

    test('art3m1s manifest keeps all supported keys', () {
      final manifest = GameManifest(
        name: 'Artemis Game',
        engine: GameEngineKind.art3m1s,
        environmentPatchEnabled: true,
        fontOverride: 'font/x.ttf',
        reportedOs: 'ps4',
        runtimePlatform: 'ANDROID',
      );
      final json = manifest.toJson();
      expect(json['engine'], 'art3m1s');
      expect(json['environmentPatchEnabled'], isTrue);
      expect(json['fontOverride'], 'font/x.ttf');
      expect(json['reportedOs'], 'ps4');
      expect(json['runtimePlatform'], 'ANDROID');
    });

    test('legacy Artemis-only fields are not applied to rfvp entries', () {
      final manifest = GameManifest.parse(
        utf8.encode(
          jsonEncode({
            'engine': 'rfvp',
            'environmentPatchEnabled': true,
            'fontOverride': 'font/x.ttf',
            'reportedOs': 'ps4',
            'runtimePlatform': 'ANDROID',
            'translationEnabled': true,
          }),
        ),
      )!;
      final entry = GameEntry(
        name: 'g',
        path: '/tmp/g',
        source: GameSource.directory,
        engine: GameEngineKind.rfvp,
        addedAt: DateTime(2026),
      );
      final applied = manifest.applyTo(entry);
      expect(applied.translationEnabled, isTrue);
      expect(applied.environmentPatchEnabled, isFalse);
      // RFVP 后端支持运行时字体覆盖，清单字体照常应用。
      expect(applied.fontOverridePath, 'font/x.ttf');
      expect(applied.reportedOs, isEmpty);
      expect(applied.runtimePlatform, 'WINDOWS');
    });

    test('engine capability sets match the editing surface', () {
      expect(
        GameEngineKind.art3m1s.supportedGameSettings,
        isNot(contains(GameSettingField.katzeScriptEncoding)),
      );
      expect(
        GameEngineKind.katze.supportedGameSettings,
        contains(GameSettingField.katzeScriptEncoding),
      );
      final rfvp = GameEngineKind.rfvp.supportedGameSettings;
      expect(rfvp.contains(GameSettingField.displayName), isTrue);
      expect(rfvp.contains(GameSettingField.translationEnabled), isTrue);
      expect(rfvp.contains(GameSettingField.inputGate), isTrue);
      expect(rfvp.contains(GameSettingField.fontOverride), isTrue);
      expect(GameEngineKind.art3m1s.supportsPfsArchives, isTrue);
      expect(GameEngineKind.rfvp.supportsPfsArchives, isFalse);
      final krkr = GameEngineKind.krkr.supportedGameSettings;
      expect(krkr.contains(GameSettingField.displayName), isTrue);
      expect(krkr.contains(GameSettingField.inputGate), isTrue);
      expect(krkr.contains(GameSettingField.translationEnabled), isFalse);
      expect(krkr.contains(GameSettingField.fontOverride), isFalse);
      expect(GameEngineKind.krkr.supportsPfsArchives, isFalse);
      final katze = GameEngineKind.katze.supportedGameSettings;
      expect(katze, contains(GameSettingField.translationEnabled));
      expect(katze, contains(GameSettingField.translationPatchPath));
      final siglus = GameEngineKind.siglus.supportedGameSettings;
      expect(siglus.contains(GameSettingField.inputGate), isTrue);
      expect(siglus.contains(GameSettingField.translationEnabled), isTrue);
      expect(siglus.contains(GameSettingField.translationPatchPath), isTrue);
      expect(siglus.contains(GameSettingField.krkrEntryXp3), isFalse);
      expect(GameEngineKind.siglus.supportsPfsArchives, isFalse);
    });
  });
}
