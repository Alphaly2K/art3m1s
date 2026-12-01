import 'dart:async';

import 'package:art3m1s/engine/backends/renpy/renpy_engine_runtime.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test('closing waits for an in-flight Ren’Py launch to unwind', () async {
    const bridge = 'assets/renpy/art3m1s_bridge.py';
    const assetChannel = 'flutter/assets';
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    final bridgeRequested = Completer<void>();
    final bridgeResponse = Completer<ByteData?>();
    final messenger = binding.defaultBinaryMessenger;
    messenger.setMockMessageHandler(assetChannel, (_) {
      bridgeRequested.complete();
      return bridgeResponse.future;
    });
    final runtime = RenpyEngineRuntime();
    await runtime.prepareProject(
      projectPath: '.',
      isArchive: false,
      environmentPatchEnabled: false,
      platform: 'TEST',
    );
    final loading = runtime.loadProjectBytes(Uint8List(0));
    addTearDown(() async {
      if (!bridgeResponse.isCompleted) bridgeResponse.complete(ByteData(0));
      await runtime.close();
      await loading;
      rootBundle.evict(bridge);
      messenger.setMockMessageHandler(assetChannel, null);
    });
    await bridgeRequested.future;
    var closed = false;
    final closing = runtime.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);

    bridgeResponse.complete(ByteData(0));
    await closing;
    expect(await loading, isFalse);
  });
}
