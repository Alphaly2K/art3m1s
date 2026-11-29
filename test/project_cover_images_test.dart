import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:art3m1s/adaptive/project_cover_picker.dart';
import 'package:art3m1s/adaptive/ps5_chrome.dart';
import 'package:art3m1s/models/game_engine.dart';
import 'package:art3m1s/engine/assets/project_cover_images.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGPocFH6DwAENAHujAhQ2AAAAABJRU5ErkJggg==',
);

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('cover-catalog-'));
  tearDown(() => root.deleteSync(recursive: true));

  test('PAC results keep their source archive and exact byte range', () async {
    final path = _write(root, 'graphics.pac', _pac('TITLE.PNG', _png));
    _write(root, 'other.pac', [0]);
    _write(root, 'unpacked.png', _png);
    final catalog = await ProjectCoverImages(
      root.path,
      GameEngineKind.sena,
    ).scan();
    expect(catalog.images.map((image) => image.name), [
      'TITLE.PNG',
      'unpacked.png',
    ]);
    expect(catalog.images.first.archiveName, 'graphics.pac');
    expect(catalog.skippedArchives, ['other.pac']);
    expect((await catalog.images.first.read())?.bytes, _png);
    expect(await File(path).readAsBytes(), _pac('TITLE.PNG', _png));
  });

  test('XP3 reads compressed indices and split entries', () async {
    _write(root, 'image.xp3', _xp3(_png));
    final catalog = await ProjectCoverImages(
      root.path,
      GameEngineKind.krkr,
    ).scan();
    expect(catalog.skippedArchives, isEmpty);
    final image = catalog.images.single;
    expect(image.name, '画像/title.png');
    expect((await image.read())?.bytes, _png);
  });

  test('XP3 indexes TLG and PAC recognizes extensionless PGD images', () async {
    _write(root, 'image.xp3', _xp3(_png, entryName: '画像/TITLE.TLG'));
    _write(root, 'graphics.pac', _pac('TITLE_BG', ascii.encode('PGD3')));
    _write(root, 'script.pac', _pac('SCRIPT', ascii.encode('not an image')));
    final krkr = await ProjectCoverImages(
      root.path,
      GameEngineKind.krkr,
    ).scan();
    final sena = await ProjectCoverImages(
      root.path,
      GameEngineKind.sena,
    ).scan();
    expect(krkr.images.single.name, '画像/TITLE.TLG');
    expect(sena.images.single.name, 'TITLE_BG');
  });

  test('RFVP lists an image without requiring a filename extension', () async {
    final name = ascii.encode('TITLE_BG\u0000');
    final data = ascii.encode('hzc1fixture');
    final index = ByteData(20)
      ..setUint32(0, 1, Endian.little)
      ..setUint32(4, name.length, Endian.little)
      ..setUint32(8, 0, Endian.little)
      ..setUint32(12, 20 + name.length, Endian.little)
      ..setUint32(16, data.length, Endian.little);
    _write(root, 'graphics.bin', [
      ...index.buffer.asUint8List(),
      ...name,
      ...data,
    ]);
    final catalog = await ProjectCoverImages(
      root.path,
      GameEngineKind.rfvp,
    ).scan();
    expect(catalog.skippedArchives, isEmpty);
    expect(catalog.images.single.name, 'TITLE_BG');
    expect(catalog.images.single.archiveName, 'graphics.bin');
  });

  testWidgets('search and select a cover from a game archive', (tester) async {
    _write(root, 'graphics.pac', _pac('TITLE.PNG', _png));
    _write(root, 'other.png', _png);
    Uint8List? chosen;
    final source = ProjectCoverImages(root.path, GameEngineKind.sena);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              return TextButton(
                onPressed: () async =>
                    chosen = await showProjectCoverPicker(context, source),
                child: const Text('选择封面'),
              );
            },
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('选择封面'));
      await _waitFor(
        tester,
        () => find.text('TITLE.PNG').evaluate().isNotEmpty,
      );
      await tester.enterText(find.byType(TextField), 'graphics');
      await tester.pump();
      expect(find.text('other.png'), findsNothing);
      await tester.tap(find.text('TITLE.PNG'));
      await _waitFor(tester, () {
        final button = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, '用作封面'),
        );
        return button.onPressed != null;
      });
      await tester.tap(find.text('用作封面'));
      await tester.pump();
      expect(chosen, isNotNull);
      expect(chosen!.take(8), _png.take(8));
    });
  });

  testWidgets('big screen can dismiss the cover picker with its gamepad', (
    tester,
  ) async {
    final source = ProjectCoverImages(root.path, GameEngineKind.sena);
    await tester.pumpWidget(
      Ps5ChromeScope(
        enabled: true,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                return TextButton(
                  onPressed: () => showProjectCoverPicker(context, source),
                  child: const Text('选择封面'),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('选择封面'));
      await _waitFor(
        tester,
        () => find.text('游戏资源中没有可预览的图片').evaluate().isNotEmpty,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
      await tester.pumpAndSettle();
      expect(find.text('从游戏资源选择封面'), findsNothing);
    });
  });
}

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    await tester.pump(const Duration(milliseconds: 32));
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Cover picker did not finish loading');
}

String _write(Directory root, String name, List<int> data) {
  final file = File('${root.path}${Platform.pathSeparator}$name');
  file.writeAsBytesSync(data);
  return file.path;
}

Uint8List _pac(String name, List<int> payload) {
  const records = 0x0c + 255 * 8;
  const start = records + 40;
  final header = ByteData(start);
  header.setUint32(0x0c + name.codeUnitAt(0) * 8 + 4, 1, Endian.little);
  header.setUint32(records + 32, payload.length, Endian.little);
  header.setUint32(records + 36, start, Endian.little);
  final bytes = header.buffer.asUint8List();
  final encoded = ascii.encode(name);
  bytes.setRange(records, records + encoded.length, encoded);
  return Uint8List.fromList([...bytes, ...payload]);
}

Uint8List _xp3(Uint8List payload, {String entryName = '画像/title.png'}) {
  final first = payload.sublist(0, 9);
  final second = payload.sublist(9);
  final compressed = zlib.encode(second);
  final info = ByteData(22 + entryName.length * 2)
    ..setUint64(4, payload.length, Endian.little)
    ..setUint64(12, first.length + compressed.length, Endian.little)
    ..setUint16(20, entryName.length, Endian.little);
  for (var i = 0; i < entryName.length; i++) {
    info.setUint16(22 + i * 2, entryName.codeUnitAt(i), Endian.little);
  }
  final segments = ByteData(56)
    ..setUint64(4, 19, Endian.little)
    ..setUint64(12, first.length, Endian.little)
    ..setUint64(20, first.length, Endian.little)
    ..setUint32(28, 1, Endian.little)
    ..setUint64(32, 19 + first.length, Endian.little)
    ..setUint64(40, second.length, Endian.little)
    ..setUint64(48, compressed.length, Endian.little);
  List<int> word(int value) =>
      (ByteData(8)..setUint64(0, value, Endian.little)).buffer.asUint8List();
  List<int> chunk(String type, List<int> body) => [
    ...ascii.encode(type),
    ...word(body.length),
    ...body,
  ];
  final index = chunk('File', [
    ...chunk('info', info.buffer.asUint8List()),
    ...chunk('segm', segments.buffer.asUint8List()),
  ]);
  final packed = zlib.encode(index);
  return Uint8List.fromList([
    ...[0x58, 0x50, 0x33, 0x0d, 0x0a, 0x20, 0x0a, 0x1a, 0x8b, 0x67, 0x01],
    ...word(19 + first.length + compressed.length),
    ...first,
    ...compressed,
    1,
    ...word(packed.length),
    ...word(index.length),
    ...packed,
  ]);
}
