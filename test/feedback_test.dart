import 'package:art3m1s/adaptive/feedback.dart';
import 'package:art3m1s/adaptive/ps5_chrome.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('big screen replaces its notification without blocking input', (
    tester,
  ) async {
    late BuildContext overlayContext;
    var presses = 0;
    await tester.pumpWidget(
      Ps5ChromeScope(
        enabled: true,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                overlayContext = context;
                return Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 76, right: 24),
                    child: TextButton(
                      onPressed: () => presses++,
                      child: const Text('操作'),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );

    notify(overlayContext, '准备中');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('准备中'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    final position = tester.getTopRight(find.text('准备中'));
    expect(position.dx, greaterThan(700));
    expect(position.dy, lessThan(150));

    await tester.tap(find.text('操作'));
    expect(presses, 1);
    notify(overlayContext, '导入完成');
    await tester.pump();
    expect(find.text('准备中'), findsNothing);
    expect(find.text('导入完成'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 3250));
    expect(find.text('导入完成'), findsNothing);
  });

  testWidgets('blocking progress can update and close', (tester) async {
    late BuildContext overlayContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            overlayContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final progress = showBlockingProgress(
      overlayContext,
      title: '正在导入游戏',
      message: '准备中…',
    );
    expect(progress, isNotNull);
    await tester.pump();
    expect(find.text('准备中…'), findsOneWidget);

    progress!.update('已复制 1 个文件');
    await tester.pump();
    expect(find.text('已复制 1 个文件'), findsOneWidget);

    progress.close();
    await tester.pump();
    expect(find.text('正在导入游戏'), findsNothing);
  });

  testWidgets('blocking progress uses PS5 panel in big screen mode', (
    tester,
  ) async {
    late BuildContext overlayContext;
    await tester.pumpWidget(
      Ps5ChromeScope(
        enabled: true,
        child: MaterialApp(
          home: Builder(
            builder: (context) {
              overlayContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    final progress = showBlockingProgress(
      overlayContext,
      title: '正在导入游戏',
      message: '请稍候…',
    );
    expect(progress, isNotNull);
    await tester.pump();
    expect(find.byType(Ps5Panel), findsOneWidget);
    expect(find.text('请稍候…'), findsOneWidget);

    progress!.close();
    await tester.pump();
  });
}
