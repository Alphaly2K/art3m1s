import 'dart:io';
import 'dart:ui' as ui;

import 'package:art3m1s/adaptive/project_cover_picker.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/services/app_data_paths.dart';
import 'package:art3m1s/engine/assets/project_cover_images.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final root = Directory('tool/integration_tests/fixtures/cover').absolute;
  final support = Directory.systemTemp.createTempSync('art3m1s-cover-test-');
  File('${support.path}/.storage-layout-v2').writeAsStringSync('2\n');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(paths, (call) async {
    expect(call.method, 'getApplicationSupportDirectory');
    return support.path;
  });
  tearDownAll(() {
    messenger.setMockMethodCallHandler(paths, null);
    support.deleteSync(recursive: true);
  });
  for (final (engine, directory, archive, name, width, height, top, changed)
      in [
        (
          GameEngineKind.krkr,
          'krkr',
          'images.xp3',
          'TITLE.TLG',
          48,
          24,
          [195, 125, 160, 255],
          [195, 125, 160, 255],
        ),
        (
          GameEngineKind.sena,
          'sena',
          'scenes.pac',
          'TITLE_DELTA',
          32,
          16,
          [28, 157, 193, 255],
          [227, 226, 193, 255],
        ),
      ]) {
    testWidgets('$engine packaged decoder can preview and save cover', (
      tester,
    ) async {
      String? saved;
      final source = ProjectCoverImages('${root.path}/$directory', engine);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  final bytes = await showProjectCoverPicker(context, source);
                  if (bytes != null) {
                    saved = await AppDataPaths.saveCoverImage(bytes, directory);
                  }
                },
                child: const Text('选择封面'),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await tester.tap(find.text('选择封面'));
        await until(tester, () => find.text(name).evaluate().isNotEmpty);
        await tester.enterText(find.byType(TextField), archive);
        await tester.pump();
        await tester.tap(find.text(name));
        await until(tester, () {
          expect(find.text('无法解码这张图片'), findsNothing);
          return tester
                  .widget<FilledButton>(
                    find.widgetWithText(FilledButton, '用作封面'),
                  )
                  .onPressed !=
              null;
        });
        await tester.tap(find.text('用作封面'));
        await until(tester, () => saved != null);
        final file = File(saved!);
        expect(file.path, startsWith('${support.path}/covers/'));
        final bytes = await file.readAsBytes();
        expect(bytes.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
        final codec = await ui.instantiateImageCodec(bytes);
        final frame = await codec.getNextFrame();
        try {
          expect((frame.image.width, frame.image.height), (width, height));
          final rgba = (await frame.image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!.buffer.asUint8List();
          expect(pixel(rgba, width, 0, 0), top);
          expect(pixel(rgba, width, 8, 4), changed);
        } finally {
          frame.image.dispose();
          codec.dispose();
        }
      });
    });
  }
}

List<int> pixel(Uint8List bytes, int width, int x, int y) {
  final position = (y * width + x) * 4;
  return bytes.sublist(position, position + 4);
}

Future<void> until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 120; i++) {
    await tester.pump(const Duration(milliseconds: 32));
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('The cover operation did not complete');
}
