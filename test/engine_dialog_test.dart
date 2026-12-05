import 'package:art3m1s/adaptive/ps5_chrome.dart';
import 'package:art3m1s/engine/engine_runtime.dart';
import 'package:art3m1s/widgets/engine_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('engine choices return the selected script value', (
    tester,
  ) async {
    EngineDialogResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              child: const Text('Open'),
              onPressed: () async {
                result = await showEngineDialog(
                  context,
                  const EngineDialogRequest(
                    title: 'Game',
                    message: 'Continue?',
                    hasCancel: false,
                    hasTextField: false,
                    textFieldSize: null,
                    initialText: '',
                    choices: [
                      (label: 'YES', value: 0),
                      (label: 'NO', value: 1),
                      (label: 'CANCEL', value: 2),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Continue?'), findsOneWidget);
    await tester.tap(find.text('CANCEL'));
    await tester.pumpAndSettle();
    expect(result?.choice, 2);
  });

  testWidgets('big screen engine dialog adapts controls and back key rules', (
    tester,
  ) async {
    EngineDialogResult? promptResult;
    EngineDialogResult? choiceResult;
    await tester.pumpWidget(
      Ps5ChromeScope(
        enabled: true,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                children: [
                  TextButton(
                    child: const Text('Prompt'),
                    onPressed: () async {
                      promptResult = await showEngineDialog(
                        context,
                        const EngineDialogRequest(
                          title: 'Input',
                          message: 'Enter name',
                          hasCancel: true,
                          hasTextField: true,
                          textFieldSize: 16,
                          initialText: 'abc',
                          choices: [],
                        ),
                      );
                    },
                  ),
                  TextButton(
                    child: const Text('Choices'),
                    onPressed: () async {
                      choiceResult = await showEngineDialog(
                        context,
                        const EngineDialogRequest(
                          title: 'Confirm',
                          message: 'Proceed?',
                          hasCancel: false,
                          hasTextField: false,
                          textFieldSize: null,
                          initialText: '',
                          choices: [
                            (label: 'YES', value: 0),
                            (label: 'NO', value: 1),
                          ],
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Prompt'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byType(Ps5Field), findsOneWidget);
    expect(find.byType(Ps5Button), findsNWidgets(2));
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(promptResult?.accepted, isFalse);

    await tester.tap(find.text('Choices'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
    await tester.pump();
    expect(find.text('Proceed?'), findsOneWidget);
    await tester.tap(find.text('NO'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(choiceResult?.choice, 1);
  });
}
