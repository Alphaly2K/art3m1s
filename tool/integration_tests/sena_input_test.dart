import 'dart:io';
import 'dart:typed_data';

import 'package:art3m1s/engine/backends/sena/sena_engine_runtime.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'Host primary click releases PAL wait and secondary click does not',
    () async {
      final root = Directory.systemTemp.createTempSync('art3m1s-sena-input-');
      addTearDown(() => root.deleteSync(recursive: true));
      final script = BytesBuilder()..add('Sv20'.codeUnits);
      // Push the click wait mode and an infinite duration, then wait and halt.
      for (final word in [
        0,
        12,
        0x1001f,
        1,
        0x1001f,
        0xffffffff,
        0x100fc,
        0x10015,
      ]) {
        script.add(
          (ByteData(4)..setUint32(0, word, Endian.little)).buffer.asUint8List(),
        );
      }
      File.fromUri(
        root.uri.resolve('script.src'),
      ).writeAsBytesSync(script.takeBytes());
      File.fromUri(root.uri.resolve('archive.dat')).writeAsStringSync('data');
      for (final name in ['Point.dat', 'File.dat', 'Text.dat', 'Mem.dat']) {
        File.fromUri(root.uri.resolve(name)).createSync();
      }
      final runtime = SenaEngineRuntime();
      addTearDown(runtime.shutdown);
      await runtime.initialize();
      expect(runtime.isInitialized, isTrue);
      final project = await runtime.prepareProject(
        projectPath: root.path,
        isArchive: false,
        environmentPatchEnabled: false,
        platform: 'WINDOWS',
      );
      runtime.setSaveDir(Directory.fromUri(root.uri.resolve('saves')).path);
      runtime.createRuntime(1280, 720);
      expect(runtime.loadProjectBytes(project!), isTrue);
      runtime.advanceWithoutRender(16);
      runtime.feedMouse(160, 120);
      runtime.feedMouseButton(2, true);
      runtime.feedMouseButton(2, false);
      for (var tick = 0; tick < 3; tick++) {
        expect(runtime.advanceWithoutRender(16), isTrue);
      }
      expect(runtime.isExitRequested(), isFalse);

      runtime.feedMouseButton(1, true);
      runtime.feedMouseButton(1, false);
      for (var tick = 0; tick < 3 && !runtime.isExitRequested(); tick++) {
        runtime.advanceWithoutRender(16);
      }
      expect(runtime.isExitRequested(), isTrue);
    },
  );
}
