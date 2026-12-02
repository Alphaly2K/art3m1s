import 'dart:io';
import 'dart:typed_data';

import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/services/game_importer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('discoverBasePfsFiles returns every game but not split volumes', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_multi_pfs_');
    addTearDown(() => root.deleteSync(recursive: true));

    File('${root.path}${Platform.pathSeparator}zeta.pfs').writeAsBytesSync([1]);
    File(
      '${root.path}${Platform.pathSeparator}zeta.pfs.000',
    ).writeAsBytesSync([2]);
    final nested = Directory('${root.path}${Platform.pathSeparator}nested')
      ..createSync();
    File(
      '${nested.path}${Platform.pathSeparator}Alpha.PFS',
    ).writeAsBytesSync([3]);
    File(
      '${nested.path}${Platform.pathSeparator}readme.txt',
    ).writeAsBytesSync([4]);

    final discovered = GameImporter.discoverBasePfsFiles(root.path);

    expect(discovered, [
      '${nested.path}${Platform.pathSeparator}Alpha.PFS',
      '${root.path}${Platform.pathSeparator}zeta.pfs',
    ]);
  });

  test('discoverBasePfsFiles safely handles a missing directory', () {
    expect(
      GameImporter.discoverBasePfsFiles(
        '${Directory.systemTemp.path}${Platform.pathSeparator}missing-art3m1s',
      ),
      isEmpty,
    );
  });

  test(
    'discoverUnpackedProjects finds system.ini roots and ignores nested copies',
    () {
      final root = Directory.systemTemp.createTempSync('art3m1s_unpacked_');
      addTearDown(() => root.deleteSync(recursive: true));

      File(
        '${root.path}${Platform.pathSeparator}system.ini',
      ).writeAsStringSync('[boot]');
      Directory('${root.path}${Platform.pathSeparator}image').createSync();
      File(
        '${root.path}${Platform.pathSeparator}image${Platform.pathSeparator}system.ini',
      ).writeAsStringSync('not a game');

      expect(GameImporter.discoverUnpackedProjects(root.path), [root.path]);
    },
  );

  test('discoverUnpackedProjects finds RFVP roots by HCB marker', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_rfvp_');
    addTearDown(() => root.deleteSync(recursive: true));

    File(
      '${root.path}${Platform.pathSeparator}World.hcb',
    ).writeAsBytesSync([1, 2, 3]);
    Directory('${root.path}${Platform.pathSeparator}save').createSync();
    File(
      '${root.path}${Platform.pathSeparator}save${Platform.pathSeparator}Other.hcb',
    ).writeAsBytesSync([4]);

    expect(GameImporter.discoverUnpackedProjects(root.path), [root.path]);
    expect(GameImporter.detectDirectoryEngine(root.path), GameEngineKind.rfvp);
  });

  test(
    'RNScripter recognizes split and encrypted scripts without matching numbered text',
    () {
      final root = Directory.systemTemp.createTempSync('art3m1s_rnscripter_');
      addTearDown(() => root.deleteSync(recursive: true));

      final plain = Directory.fromUri(root.uri.resolve('plain/'))..createSync();
      File.fromUri(plain.uri.resolve('00.TXT')).writeAsStringSync('*define\n');
      File.fromUri(
        plain.uri.resolve('02.txt'),
      ).writeAsStringSync('game\n*start\nend\n');
      final utf8 = Directory.fromUri(root.uri.resolve('utf8/'))..createSync();
      File.fromUri(utf8.uri.resolve('00.UTF')).writeAsStringSync('﻿*define\n');
      File.fromUri(
        utf8.uri.resolve('02.utf'),
      ).writeAsStringSync('game\n*start\nend\n');
      File.fromUri(utf8.uri.resolve('0.utf.txt')).writeAsStringSync('notes');
      File.fromUri(utf8.uri.resolve('0.txt')).writeAsStringSync('notes');
      final utf8Text = Directory.fromUri(root.uri.resolve('utf8text/'))
        ..createSync();
      File.fromUri(
        utf8Text.uri.resolve('0.utf.txt'),
      ).writeAsStringSync('*define\n');
      File.fromUri(
        utf8Text.uri.resolve('2.utf.txt'),
      ).writeAsStringSync('game\n*start\nend\n');
      final encrypted = Directory.fromUri(root.uri.resolve('encrypted/'))
        ..createSync();
      File.fromUri(encrypted.uri.resolve('NSCRIPT.DAT')).writeAsBytesSync(
        '*define\r\ngame\r\n*start\r\nend\r\n'.codeUnits
            .map((c) => c ^ 0x84)
            .toList(),
      );
      final notes = Directory.fromUri(root.uri.resolve('notes/'))..createSync();
      File.fromUri(notes.uri.resolve('0.txt')).writeAsStringSync('game notes');
      File.fromUri(notes.uri.resolve('1.txt')).writeAsStringSync('read this');
      File.fromUri(
        notes.uri.resolve('NSCRIPT.DAT'),
      ).writeAsStringSync('not a script');

      expect(
        GameImporter.discoverUnpackedProjects(
          root.path,
        ).map(GameImporter.normalizeLibraryPath),
        unorderedEquals([
          GameImporter.normalizeLibraryPath(plain.path),
          GameImporter.normalizeLibraryPath(utf8.path),
          GameImporter.normalizeLibraryPath(utf8Text.path),
          GameImporter.normalizeLibraryPath(encrypted.path),
        ]),
      );
      for (final game in [plain, utf8, utf8Text, encrypted]) {
        expect(
          GameImporter.detectDirectoryEngine(game.path),
          GameEngineKind.rnscripter,
        );
        expect(
          GameImporter.resolveProjectEngine(
            game.path,
            isArchive: false,
            declaredEngine: GameEngineKind.art3m1s,
          ),
          GameEngineKind.rnscripter,
        );
      }
      expect(
        GameImporter.detectDirectoryEngine(notes.path),
        GameEngineKind.art3m1s,
      );
    },
  );

  test(
    'Ethornell detects system archives without claiming other ARC files',
    () {
      final root = Directory.systemTemp.createTempSync('art3m1s_ethornell_');
      addTearDown(() => root.deleteSync(recursive: true));
      Directory project(String name) =>
          Directory.fromUri(root.uri.resolve('$name/'))..createSync();

      final pack = project('pack');
      File.fromUri(
        pack.uri.resolve('SYSTEM.ARC'),
      ).writeAsStringSync('PackFile    ');
      File.fromUri(pack.uri.resolve('system.ini')).createSync();
      final buriko = project('buriko');
      File.fromUri(
        buriko.uri.resolve('system.arc'),
      ).writeAsStringSync('BURIKO ARC20');
      final unrelated = project('unrelated');
      File.fromUri(
        unrelated.uri.resolve('system.arc'),
      ).writeAsStringSync('Not an archive');
      File.fromUri(
        unrelated.uri.resolve('data.arc'),
      ).writeAsStringSync('BURIKO ARC20');

      expect(
        GameImporter.discoverUnpackedProjects(
          root.path,
        ).map(GameImporter.normalizeLibraryPath),
        unorderedEquals(
          [pack.path, buriko.path].map(GameImporter.normalizeLibraryPath),
        ),
      );
      for (final game in [pack, buriko]) {
        expect(
          GameImporter.resolveProjectEngine(
            game.path,
            isArchive: false,
            declaredEngine: GameEngineKind.art3m1s,
          ),
          GameEngineKind.ethornell,
        );
      }
      expect(
        GameImporter.detectDirectoryEngine(unrelated.path),
        GameEngineKind.art3m1s,
      );

      File.fromUri(pack.uri.resolve('data.pfs')).createSync();
      expect(
        GameImporter.detectDirectoryEngine(pack.path),
        GameEngineKind.art3m1s,
      );
    },
  );

  test('Ren’Py detects nested project scripts and keeps the selected root', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_renpy_');
    addTearDown(() => root.deleteSync(recursive: true));
    final project = Directory.fromUri(root.uri.resolve('Project Name/'));
    final scripts = Directory.fromUri(project.uri.resolve('game/scripts/'))
      ..createSync(recursive: true);
    File.fromUri(scripts.uri.resolve('scene.txt')).writeAsStringSync('data');
    expect(GameImporter.discoverUnpackedProjects(root.path), isEmpty);
    File.fromUri(
      scripts.uri.resolve('scene.rpy'),
    ).writeAsStringSync('label start:');

    final discovered = GameImporter.discoverUnpackedProjects(root.path);
    expect(discovered, hasLength(1));
    expect(
      GameImporter.isSameLibraryPath(discovered.single, project.path),
      isTrue,
    );
    expect(
      GameImporter.detectDirectoryEngine(
        '${project.path}${Platform.pathSeparator}',
      ),
      GameEngineKind.renpy,
    );
    expect(GameEngineKind.fromId('renpy'), GameEngineKind.renpy);
  });

  test('Ren’Py app imports keep the bundle as one library entry', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_renpy_app_');
    addTearDown(() => root.deleteSync(recursive: true));
    final app = Directory.fromUri(root.uri.resolve('Story.app/'));
    Directory.fromUri(
      app.uri.resolve('Contents/Resources/autorun/game/'),
    ).createSync(recursive: true);
    File.fromUri(
      app.uri.resolve('Contents/Info.plist'),
    ).writeAsStringSync('<plist/>');
    File.fromUri(
      app.uri.resolve('Contents/Resources/autorun/game/archive.rpa'),
    ).writeAsBytesSync([0]);

    final discovered = GameImporter.probeGameFolder(root.path).projects;
    expect(discovered, hasLength(1));
    expect(GameImporter.isSameLibraryPath(discovered.single, app.path), isTrue);
    expect(
      GameImporter.detectDirectoryEngine(
        '${app.path}${Platform.pathSeparator}',
      ),
      GameEngineKind.renpy,
    );
  });

  test('Siglus needs both root markers and preserves Artemis priority', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_siglus_');
    addTearDown(() => root.deleteSync(recursive: true));
    final game = Directory('${root.path}${Platform.pathSeparator}game')
      ..createSync();
    File(
      '${game.path}${Platform.pathSeparator}Scene.PCK',
    ).writeAsBytesSync([1]);
    expect(GameImporter.discoverUnpackedProjects(root.path), isEmpty);
    File(
      '${game.path}${Platform.pathSeparator}Gameexe.DAT',
    ).writeAsBytesSync([2]);
    expect(GameImporter.probeGameFolder(root.path).projects, [game.path]);
    expect(
      GameImporter.detectDirectoryEngine(game.path),
      GameEngineKind.siglus,
    );
    File(
      '${game.path}${Platform.pathSeparator}system.ini',
    ).writeAsStringSync('[boot]');
    expect(
      GameImporter.detectDirectoryEngine(game.path),
      GameEngineKind.art3m1s,
    );
  });

  test('Siglus Data bootstrap files are discovered at the game root', () {
    final game = Directory.systemTemp.createTempSync('art3m1s_siglus_data_');
    addTearDown(() => game.deleteSync(recursive: true));
    Directory.fromUri(game.uri.resolve('Data/')).createSync();
    File.fromUri(game.uri.resolve('Data/Scene.pck')).writeAsBytesSync([1]);
    File.fromUri(game.uri.resolve('Data/GameexeEN.ini')).writeAsStringSync('');

    expect(GameImporter.discoverUnpackedProjects(game.path), [game.path]);
    expect(
      GameImporter.detectDirectoryEngine(game.path),
      GameEngineKind.siglus,
    );
  });

  test('system.ini pairs with PAC or PFS and prefers PFS when both exist', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_sena_');
    addTearDown(() => root.deleteSync(recursive: true));
    File.fromUri(root.uri.resolve('Data.PAC')).writeAsBytesSync([0]);
    expect(
      GameImporter.detectDirectoryEngine(root.path),
      GameEngineKind.art3m1s,
    );

    File.fromUri(root.uri.resolve('SYSTEM.INI')).writeAsStringSync('[boot]');
    expect(GameImporter.detectDirectoryEngine(root.path), GameEngineKind.sena);
    File.fromUri(root.uri.resolve('Data.PFS')).writeAsBytesSync([0]);
    expect(
      GameImporter.detectDirectoryEngine(root.path),
      GameEngineKind.art3m1s,
    );
  });

  test(
    'a Softpal script inside a PAC identifies a project without system.ini',
    () {
      final parent = Directory.systemTemp.createTempSync('art3m1s_softpal_');
      addTearDown(() => parent.deleteSync(recursive: true));
      final root = Directory('${parent.path}${Platform.pathSeparator}game')
        ..createSync();
      final pack = File.fromUri(root.uri.resolve('Data.PAC'));
      const bucket = 0x0c + 0x53 * 8;
      const record = 0x0c + 255 * 8;
      const payload = record + 40;
      final bytes = Uint8List(payload + 4);
      final index = ByteData.sublistView(bytes);
      index.setUint32(bucket + 4, 1, Endian.little);
      bytes.setAll(record, 'SCRIPT.SRC'.codeUnits);
      index.setUint32(record + 32, 4, Endian.little);
      index.setUint32(record + 36, payload, Endian.little);
      pack.writeAsBytesSync(bytes);
      expect(
        GameImporter.detectDirectoryEngine(root.path),
        GameEngineKind.art3m1s,
      );

      bytes.setAll(payload, 'Sv20'.codeUnits);
      pack.writeAsBytesSync(bytes);
      expect(GameImporter.probeGameFolder(parent.path).projects, [root.path]);
      expect(
        GameImporter.resolveProjectEngine(
          root.path,
          isArchive: false,
          declaredEngine: GameEngineKind.art3m1s,
        ),
        GameEngineKind.sena,
      );
    },
  );

  test('directory detection prefers Artemis when system.ini is present', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_mixed_');
    addTearDown(() => root.deleteSync(recursive: true));

    File(
      '${root.path}${Platform.pathSeparator}system.ini',
    ).writeAsStringSync('[boot]');
    File(
      '${root.path}${Platform.pathSeparator}World.hcb',
    ).writeAsBytesSync([1]);

    expect(
      GameImporter.detectDirectoryEngine(root.path),
      GameEngineKind.art3m1s,
    );
  });

  test('discovers KRKR roots by data.xp3 case-insensitively', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_krkr_');
    addTearDown(() => root.deleteSync(recursive: true));
    final game = Directory('${root.path}${Platform.pathSeparator}game')
      ..createSync();
    File('${game.path}${Platform.pathSeparator}DATA.XP3').writeAsBytesSync([1]);
    Directory('${game.path}${Platform.pathSeparator}savedata').createSync();
    File(
      '${game.path}${Platform.pathSeparator}savedata${Platform.pathSeparator}patch.xp3',
    ).writeAsBytesSync([2]);

    expect(GameImporter.discoverUnpackedProjects(root.path), [game.path]);
    expect(GameImporter.detectDirectoryEngine(game.path), GameEngineKind.krkr);
  });

  test('detects KRKR root with startup.tjs or multiple XP3 files', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_krkr_markers_');
    addTearDown(() => root.deleteSync(recursive: true));
    final startup = Directory('${root.path}${Platform.pathSeparator}startup')
      ..createSync();
    File(
      '${startup.path}${Platform.pathSeparator}Startup.TJS',
    ).writeAsBytesSync([1]);
    final soleXp3 = Directory('${root.path}${Platform.pathSeparator}sole')
      ..createSync();
    File(
      '${soleXp3.path}${Platform.pathSeparator}game.XP3',
    ).writeAsBytesSync([2]);
    File(
      '${soleXp3.path}${Platform.pathSeparator}patch.xp3',
    ).writeAsBytesSync([3]);

    expect(
      GameImporter.detectDirectoryEngine(startup.path),
      GameEngineKind.krkr,
    );
    expect(
      GameImporter.detectDirectoryEngine(soleXp3.path),
      GameEngineKind.krkr,
    );
    expect(GameImporter.discoverUnpackedProjects(soleXp3.path), [soleXp3.path]);
  });

  test(
    'discoverUnpackedProjects searches nested folders case-insensitively',
    () {
      final root = Directory.systemTemp.createTempSync(
        'art3m1s_unpacked_nested_',
      );
      addTearDown(() => root.deleteSync(recursive: true));

      final first = Directory('${root.path}${Platform.pathSeparator}NekoMiko')
        ..createSync();
      File(
        '${first.path}${Platform.pathSeparator}System.INI',
      ).writeAsStringSync('[boot]');
      final second = Directory('${root.path}${Platform.pathSeparator}other')
        ..createSync();
      File(
        '${second.path}${Platform.pathSeparator}system.ini',
      ).writeAsStringSync('[boot]');

      expect(GameImporter.discoverUnpackedProjects(root.path), [
        first.path,
        second.path,
      ]);
    },
  );

  test('discoverUnpackedProjects safely handles a missing directory', () {
    expect(
      GameImporter.discoverUnpackedProjects(
        '${Directory.systemTemp.path}${Platform.pathSeparator}missing-art3m1s-unpacked',
      ),
      isEmpty,
    );
  });
  test('library paths ignore trailing slashes and iOS /private prefix', () {
    expect(
      GameImporter.normalizeLibraryPath('/var/mobile/Containers/Data/game/'),
      '/var/mobile/Containers/Data/game',
    );
    expect(
      GameImporter.isSameLibraryPath(
        '/private/var/mobile/Containers/Data/game/',
        '/var/mobile/Containers/Data/game',
      ),
      isTrue,
    );
    expect(
      GameImporter.libraryContainsPath([
        '/var/mobile/Games/NekoMiko',
      ], '/private/var/mobile/Games/NekoMiko/'),
      isTrue,
    );
  });

  test('managed delete rejects traversal and retains nested games', () {
    final temporary = Directory.systemTemp.createTempSync('managed_boundary_');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final root = Directory('${temporary.path}/games')..createSync();
    final outside = Directory('${temporary.path}/outside')..createSync();
    File('${outside.path}/keep').writeAsStringSync('keep');
    GameImporter.deleteManagedImport('${root.path}/../outside', [root.path]);
    expect(outside.existsSync(), isTrue);
    final parent = Directory('${root.path}/collection')..createSync();
    final child = Directory('${parent.path}/game')..createSync();
    GameImporter.deleteManagedImport(
      parent.path,
      [root.path],
      retainedPaths: [child.path],
    );
    expect(child.existsSync(), isTrue);
  });

  test(
    'managed delete rejects a link to an external directory',
    () {
      final temporary = Directory.systemTemp.createTempSync('managed_link_');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final root = Directory('${temporary.path}/games')..createSync();
      final outside = Directory('${temporary.path}/outside')..createSync();
      final file = File('${outside.path}/keep')..writeAsStringSync('keep');
      final link = Link('${root.path}/linked')..createSync(outside.path);
      GameImporter.deleteManagedImport('${link.path}/keep', [root.path]);
      expect(file.existsSync(), isTrue);
    },
    skip: Platform.isWindows ? 'Symbolic links require developer mode' : false,
  );

  test('managed import delete removes the whole incoming batch', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_managed_games_');
    addTearDown(() => root.deleteSync(recursive: true));

    final incoming = Directory(
      '${root.path}${Platform.pathSeparator}incoming${Platform.pathSeparator}123',
    )..createSync(recursive: true);
    final gameDir = Directory(
      '${incoming.path}${Platform.pathSeparator}MagicalCharming',
    )..createSync();
    File(
      '${gameDir.path}${Platform.pathSeparator}system.ini',
    ).writeAsStringSync('[boot]');
    File(
      '${incoming.path}${Platform.pathSeparator}keep.txt',
    ).writeAsStringSync('stay');

    GameImporter.deleteManagedImport(gameDir.path, [root.path]);

    expect(gameDir.existsSync(), isFalse);
    expect(incoming.existsSync(), isFalse);
    expect(
      Directory('${root.path}${Platform.pathSeparator}incoming').existsSync(),
      isFalse,
    );
    expect(root.existsSync(), isTrue);
  });

  test('managed import delete prunes empty timestamp folders only', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_managed_prune_');
    addTearDown(() => root.deleteSync(recursive: true));

    final incoming = Directory(
      '${root.path}${Platform.pathSeparator}incoming${Platform.pathSeparator}456',
    )..createSync(recursive: true);
    final gameDir = Directory(
      '${incoming.path}${Platform.pathSeparator}OnlyGame',
    )..createSync();
    File(
      '${gameDir.path}${Platform.pathSeparator}system.ini',
    ).writeAsStringSync('[boot]');

    GameImporter.deleteManagedImport(gameDir.path, [root.path]);

    expect(gameDir.existsSync(), isFalse);
    expect(incoming.existsSync(), isFalse);
    expect(
      Directory('${root.path}${Platform.pathSeparator}incoming').existsSync(),
      isFalse,
    );
    expect(root.existsSync(), isTrue);
  });

  test('managed import delete does not touch unmanaged directories', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_unmanaged_');
    addTearDown(() => root.deleteSync(recursive: true));
    final outside = Directory('${root.path}${Platform.pathSeparator}original')
      ..createSync();
    File(
      '${outside.path}${Platform.pathSeparator}system.ini',
    ).writeAsStringSync('[boot]');

    GameImporter.deleteManagedImport(outside.path, [
      '${root.path}${Platform.pathSeparator}games',
    ]);

    expect(outside.existsSync(), isTrue);
  });

  test('managed pfs delete removes the whole imported directory', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_pfs_import_');
    addTearDown(() => root.deleteSync(recursive: true));
    final batch = Directory(
      '${root.path}${Platform.pathSeparator}incoming${Platform.pathSeparator}789',
    )..createSync(recursive: true);
    final dir = Directory('${batch.path}${Platform.pathSeparator}Game')
      ..createSync();
    final base = File('${dir.path}${Platform.pathSeparator}game.pfs')
      ..writeAsBytesSync([1]);
    File(
      '${dir.path}${Platform.pathSeparator}game.pfs.000',
    ).writeAsBytesSync([2]);
    File(
      '${dir.path}${Platform.pathSeparator}readme.txt',
    ).writeAsStringSync('extra');

    GameImporter.deleteManagedImport(base.path, [root.path]);

    expect(base.existsSync(), isFalse);
    expect(dir.existsSync(), isFalse);
    expect(batch.existsSync(), isFalse);
    expect(
      Directory('${root.path}${Platform.pathSeparator}incoming').existsSync(),
      isFalse,
    );
  });

  test('shared incoming batch keeps other library games', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_pfs_shared_');
    addTearDown(() => root.deleteSync(recursive: true));
    final batch = Directory(
      '${root.path}${Platform.pathSeparator}incoming${Platform.pathSeparator}321',
    )..createSync(recursive: true);
    final dir = Directory('${batch.path}${Platform.pathSeparator}Pack')
      ..createSync();
    final first = File('${dir.path}${Platform.pathSeparator}gameA.pfs')
      ..writeAsBytesSync([1]);
    File(
      '${dir.path}${Platform.pathSeparator}gameA.pfs.000',
    ).writeAsBytesSync([2]);
    final second = File('${dir.path}${Platform.pathSeparator}gameB.pfs')
      ..writeAsBytesSync([3]);
    File(
      '${dir.path}${Platform.pathSeparator}readme.txt',
    ).writeAsStringSync('shared');

    GameImporter.deleteManagedImport(
      first.path,
      [root.path],
      retainedPaths: [second.path],
    );

    expect(first.existsSync(), isFalse);
    expect(
      File('${dir.path}${Platform.pathSeparator}gameA.pfs.000').existsSync(),
      isFalse,
    );
    expect(second.existsSync(), isTrue);
    expect(
      File('${dir.path}${Platform.pathSeparator}readme.txt').existsSync(),
      isTrue,
    );
    expect(batch.existsSync(), isTrue);
  });

  test('probeGameFolder finds packed Artemis games via base .pfs', () {
    final root = Directory.systemTemp.createTempSync('art3m1s_probe_');
    addTearDown(() => root.deleteSync(recursive: true));

    // 打包游戏:没有外露 system.ini,只有 PFS 归档。
    final packed = Directory('${root.path}${Platform.pathSeparator}PackedGame')
      ..createSync();
    File(
      '${packed.path}${Platform.pathSeparator}data.pfs',
    ).writeAsBytesSync([1]);
    File(
      '${packed.path}${Platform.pathSeparator}data.pfs.000',
    ).writeAsBytesSync([2]);

    // 解包工程:自带资源 PFS,不应重复登记为独立游戏。
    final unpacked = Directory('${root.path}${Platform.pathSeparator}Unpacked')
      ..createSync();
    File(
      '${unpacked.path}${Platform.pathSeparator}system.ini',
    ).writeAsStringSync('[boot]');
    File(
      '${unpacked.path}${Platform.pathSeparator}res.pfs',
    ).writeAsBytesSync([3]);

    final probe = GameImporter.probeGameFolder(root.path);

    expect(probe.projects, [unpacked.path]);
    expect(probe.pfsArchives, [
      '${packed.path}${Platform.pathSeparator}data.pfs',
    ]);
  });
}
