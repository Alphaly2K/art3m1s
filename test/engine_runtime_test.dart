import 'dart:io';
import 'dart:typed_data';

import 'package:art3m1s/engine/backends/artemis/file_provider.dart';
import 'package:art3m1s/engine/engine_runtime_factory.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/engine/backends/artemis/art3m1s_engine_runtime.dart';
import 'package:art3m1s/engine/backends/artemis/artemis_v2_engine_runtime.dart';
import 'package:art3m1s/engine/backends/rfvp/rfvp_engine_runtime.dart';
import 'package:art3m1s/engine/backends/krkr/krkr_engine_runtime.dart';
import 'package:art3m1s/engine/backends/siglus/siglus_engine_runtime.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('engine ids keep legacy entries on Artemis', () {
    expect(GameEngineKind.fromId(null), GameEngineKind.art3m1s);
    expect(GameEngineKind.fromId('unknown'), GameEngineKind.art3m1s);
    expect(GameEngineKind.fromId('fvp'), GameEngineKind.rfvp);
    expect(GameEngineKind.fromId('RFVP'), GameEngineKind.rfvp);
    expect(GameEngineKind.fromId('krkr'), GameEngineKind.krkr);
    expect(GameEngineKind.fromId('Kirikiri'), GameEngineKind.krkr);
    expect(GameEngineKind.fromId('Siglus'), GameEngineKind.siglus);
  });

  test('Siglus uses its isolated host runtime adapter', () {
    final runtime = EngineRuntimeFactory.create(engine: GameEngineKind.siglus);
    expect(runtime, isA<SiglusEngineRuntime>());
    expect(runtime.hasActiveSharedTexture, isFalse);
    runtime.shutdown();
  });

  test('KRKR uses its isolated host runtime adapter', () {
    final runtime = EngineRuntimeFactory.create(engine: GameEngineKind.krkr);

    expect(runtime, isA<KrkrEngineRuntime>());
    expect(runtime.kind, GameEngineKind.krkr);
    expect(runtime.hasActiveSharedTexture, isFalse);
    runtime.shutdown();
  });

  test('RFVP uses its isolated host runtime adapter', () async {
    final runtime = EngineRuntimeFactory.create(engine: GameEngineKind.rfvp);

    expect(runtime, isA<RfvpEngineRuntime>());
    expect(runtime.kind, GameEngineKind.rfvp);
    expect(runtime.hasActiveSharedTexture, isFalse);
    runtime.shutdown();
  });

  test('Artemis owns its runtime bridge in the backend adapter', () {
    final runtime = EngineRuntimeFactory.create(engine: GameEngineKind.art3m1s);

    expect(runtime, isA<Art3m1sEngineRuntime>());
    expect(runtime.kind, GameEngineKind.art3m1s);
    runtime.shutdown();
  });

  test('macOS Artemis keeps explicit legacy renderers on v1', () async {
    const channel = MethodChannel('moe.alphaly.art3m1s/artemis_v2');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'hasProductionRuntime');
      return true;
    });
    try {
      await EngineRuntimeFactory.initialize();
      for (final backend in [0, 1, 3, 6]) {
        final runtime = EngineRuntimeFactory.create(
          engine: GameEngineKind.art3m1s,
          renderBackend: backend,
        );
        try {
          if (backend == 0 || backend == 1) {
            expect(runtime, isA<Art3m1sEngineRuntime>());
          } else {
            expect(runtime, isA<ArtemisV2EngineRuntime>());
          }
        } finally {
          runtime.shutdown();
        }
      }
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
      await EngineRuntimeFactory.initialize();
    }
  }, skip: !Platform.isMacOS);

  test(
    'Artemis media keeps its own asset reader for resident sessions',
    () async {
      final project = Directory.systemTemp.createTempSync('artemis-media-test');
      addTearDown(() {
        FileProvider.close();
        if (project.existsSync()) project.deleteSync(recursive: true);
      });
      final sound = File(
        '${project.path}${Platform.pathSeparator}'
        'sound${Platform.pathSeparator}bgm.ogg',
      )..createSync(recursive: true);
      sound.writeAsBytesSync(Uint8List.fromList([1, 2, 3, 4]));

      final runtime = Art3m1sEngineRuntime();
      await runtime.prepareProject(
        projectPath: project.path,
        isArchive: false,
        environmentPatchEnabled: false,
        platform: 'WINDOWS',
      );
      // 常驻会话切换时，进程级 FileProvider 索引会被 detach；媒体仍必须能从
      // 当前 runtime 自己的项目路径读取资源。
      FileProvider.detachCoreMount();

      final resolved = await runtime.media.resolveAssetForTest({
        'file': 'sound/bgm.ogg',
        'resolved_file': ':sysse/bgm.ogg',
      });
      expect(resolved, isNotNull);
      expect(resolved!.readAsBytesSync(), [1, 2, 3, 4]);

      runtime.shutdown();
    },
  );

  test('Artemis and RFVP expose frozen and suspended residency only', () async {
    for (final engine in [GameEngineKind.art3m1s, GameEngineKind.rfvp]) {
      final runtime = EngineRuntimeFactory.create(engine: engine);

      expect(
        runtime.supportedSessionStates,
        contains(EngineSessionState.frozen),
      );
      expect(
        runtime.supportedSessionStates,
        contains(EngineSessionState.suspended),
      );
      expect(
        runtime.supportedSessionStates,
        isNot(contains(EngineSessionState.hibernated)),
      );
      expect(
        await runtime.setSessionState(EngineSessionState.hibernated),
        EngineSessionState.suspended,
      );
      runtime.shutdown();
    }
  });
}
