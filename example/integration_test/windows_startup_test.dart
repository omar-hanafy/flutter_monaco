import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_monaco/flutter_monaco.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

/// A start that fails in the real WebView2, which the unit tests only
/// imitate.
///
/// WebView2 first looks for its runtime in an empty folder, so neither editor
/// can start. Both have to name the reason on screen and in the console. Then
/// the runtime is back, and Retry has to open them.
///
/// Run with:
///   cd example && flutter test integration_test/windows_startup_test.dart -d windows
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a failed start names its reason and Retry recovers', (
    tester,
  ) async {
    if (!Platform.isWindows) {
      markTestSkipped('Windows-only WebView2 startup test');
      return;
    }

    final console = <String>[];
    final originalPrint = debugPrint;
    addTearDown(() => debugPrint = originalPrint);
    debugPrint = (message, {wrapWidth}) {
      console.add('$message');
      originalPrint(message, wrapWidth: wrapWidth);
    };

    final noRuntime = await Directory.systemTemp.createTemp('no_webview2_');
    addTearDown(noRuntime.delete);
    addTearDown(() => _setRuntimeFolder(null));
    _setRuntimeFolder(noRuntime.path);

    MonacoController? editor;
    MonacoDiffController? diff;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              Expanded(
                child: MonacoEditor(
                  initialText: 'opened by Retry',
                  readyTimeout: _patience,
                  onReady: (controller) => editor = controller,
                ),
              ),
              Expanded(
                child: MonacoDiffEditor(
                  modified: 'opened by Retry',
                  readyTimeout: _patience,
                  onReady: (controller) => diff = controller,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    const reason = 'step: environment';
    final shown = find.textContaining(reason);
    await _pumpUntil(tester, () => shown.evaluate().length == 2);
    expect(shown, findsNWidgets(2));
    const code = 'PlatformException(environment_creation_failed, ';
    expect(
      console.where((line) => line.contains(reason)),
      unorderedMatches([
        startsWith('[MonacoController] Starting the editor failed: $code'),
        startsWith(
          '[MonacoDiffController] Starting the diff editor failed: $code',
        ),
      ]),
    );
    // The Windows error, here ERROR_FILE_NOT_FOUND.
    expect(find.textContaining('hresult: ${0x80070002}'), findsNWidgets(2));

    _setRuntimeFolder(null);
    for (final retry in [find.text('Retry').first, find.text('Retry').last]) {
      await tester.tap(retry);
      await tester.pump();
    }
    await _pumpUntil(tester, () => editor != null && diff != null);
    expect(await editor?.document.getText(), 'opened by Retry');
    expect(await diff?.getModifiedText(), 'opened by Retry');
  });
}

/// How long a start may take on a slow machine.
const _patience = Duration(minutes: 1);

/// Pumps until [done]. `tester.pump` does not wait real time under the live
/// binding.
Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done() && watch.elapsed < _patience) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await tester.pump();
  }
}

/// Sets the folder in which WebView2 looks for its runtime, for this process
/// only. `null` brings the installed runtime back.
void _setRuntimeFolder(String? path) => using((arena) {
  final setVariable = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
        int Function(Pointer<Utf16>, Pointer<Utf16>)
      >('SetEnvironmentVariableW');
  final succeeded = setVariable(
    'WEBVIEW2_BROWSER_EXECUTABLE_FOLDER'.toNativeUtf16(allocator: arena),
    path?.toNativeUtf16(allocator: arena) ?? nullptr,
  );
  if (succeeded == 0) throw StateError('SetEnvironmentVariableW failed');
});
