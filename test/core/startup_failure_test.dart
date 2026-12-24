import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_monaco/flutter_monaco.dart';
import 'package:flutter_monaco/src/platform/platform_webview.dart';
import 'package:flutter_monaco/src/platform/webview_native.dart' as native;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:webview_flutter_windows/webview_flutter_windows.dart' as ww;

import '../fakes/fake_platform_webview_controller.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// WebView2 as the real Windows controller sees it: refuses to start with
/// [failure], or serves a page that boots.
class _FakeWebview extends Fake implements ww.WebviewController {
  _FakeWebview(this.failure);

  final PlatformException? failure;
  final messages = StreamController<dynamic>.broadcast();
  bool disposed = false;

  void _post(Map<String, Object?> envelope) =>
      scheduleMicrotask(() => messages.add(jsonEncode({'v': 3, ...envelope})));

  @override
  Future<void> initialize() async {
    if (failure case final failure?) throw failure;
  }

  @override
  Future<void> setBackgroundColor(Color color) async {}

  @override
  Future<void> setPopupWindowPolicy(ww.WebviewPopupWindowPolicy _) async {}

  @override
  Stream<dynamic> get webMessage => messages.stream;

  @override
  Stream<ww.WebErrorStatus> get onLoadError => const Stream.empty();

  @override
  Stream<ww.LoadingState> get loadingState => const Stream.empty();

  @override
  Future<void> addVirtualHostNameMapping(
    String hostName,
    String folderPath,
    ww.WebviewHostResourceAccessKind accessKind,
  ) async {}

  @override
  Future<void> loadUrl(String url) async => _post({
    'kind': 'lifecycle',
    'name': 'pageReady',
    'protocolVersion': 3,
    'monacoVersion': 'test',
    'capabilities': ['lsp', 'diff'],
  });

  @override
  Future<dynamic> executeScript(String script) async {
    final dispatch = FakePlatformWebViewController.parseDispatch(script);
    if (dispatch == null) return null;
    _post({
      'kind': 'response',
      'id': dispatch['id'],
      'ok': true,
      'undefined': true,
    });
    if (dispatch['method'] == 'page.boot') {
      _post({'kind': 'lifecycle', 'name': 'ready'});
    }
    return null;
  }

  @override
  Future<void> dispose() async => disposed = true;
}

class _WindowsController extends native.WindowsWebViewController {
  _WindowsController(super._controller) : super.withController();

  @override
  Widget get widget => const SizedBox(key: Key('webview'));
}

typedef _Editor = Widget Function({
  void Function(Object, StackTrace)? onError,
  VoidCallback? onReady,
});

/// A start that fails names its reason in the console, hands the original
/// error to the app, and leaves nothing behind that blocks the next start.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // What webview_flutter_windows sends on a computer without a usable graphics
  // driver.
  final refused = PlatformException(
    code: 'unsupported_platform',
    message:
        'Creating the Direct3D 11 device failed '
        '(D3D11CreateDevice: HRESULT 0x887A0004).',
    details: const {'hresult': 0x887A0004, 'step': 'direct3d11'},
  );
  final namesTheReason = allOf(
    contains('unsupported_platform'),
    contains(refused.message!),
    contains('hresult: 2289696772'),
    contains('step: direct3d11'),
  );

  late PathProviderPlatform originalPaths;
  late DebugPrintCallback originalPrint;
  late Directory support;
  late List<String> console;
  late List<_FakeWebview> webviews;

  /// Every start takes the next entry: an error, or null for one that works.
  late List<PlatformException?> starts;

  setUp(() async {
    originalPaths = PathProviderPlatform.instance;
    support = await Directory.systemTemp.createTemp('monaco_startup_');
    PathProviderPlatform.instance = _FakePathProviderPlatform(support.path);
    await MonacoAssets.clearCache();
    await MonacoAssets.ensureReady();
    starts = [];
    webviews = [];
    PlatformWebViewFactory.debugCreateOverride = () {
      final webview = _FakeWebview(starts.isEmpty ? null : starts.removeAt(0));
      webviews.add(webview);
      return _WindowsController(webview);
    };
    console = [];
    originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) => console.add('$message');
  });

  tearDown(() async {
    debugPrint = originalPrint;
    PlatformWebViewFactory.debugCreateOverride = null;
    await MonacoAssets.clearCache();
    PathProviderPlatform.instance = originalPaths;
    if (support.existsSync()) await support.delete(recursive: true);
  });

  Iterable<String> reasons() => console.where((line) => line.contains('fail'));

  for (final (name, create) in <(String, Future<Object> Function())>[
    ('MonacoController', () => MonacoController.create()),
    ('MonacoDiffController', () => MonacoDiffController.create()),
  ]) {
    test('$name.create logs the reason once and throws it unchanged', () async {
      starts.add(refused);
      await expectLater(create(), throwsA(same(refused)));
      expect(reasons(), [namesTheReason]);
    });

    test('$name.create logs a platform without a web view', () async {
      final missing = UnsupportedError('no web view here');
      PlatformWebViewFactory.debugCreateOverride = () => throw missing;
      await expectLater(create(), throwsA(same(missing)));
      expect(reasons(), [contains('no web view here')]);
    });
  }

  for (final (name, editor) in <(String, _Editor)>[
    (
      'MonacoEditor',
      ({onError, onReady}) =>
          MonacoEditor(onError: onError, onReady: (_) => onReady?.call()),
    ),
    (
      'MonacoDiffEditor',
      ({onError, onReady}) =>
          MonacoDiffEditor(onError: onError, onReady: (_) => onReady?.call()),
    ),
  ]) {
    group(name, () {
      final retry = find.text('Retry');

      Future<void> show(WidgetTester tester, Widget child) =>
          tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));

      /// Pumps until [done], for about five seconds at most. The file access
      /// of a start needs real time, its timers need the fake clock.
      Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
        for (var i = 0; i < 1000 && !done(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 5));
        }
      }

      testWidgets('shows and logs the reason; Retry opens the editor', (
        tester,
      ) async {
        starts.addAll([refused, refused, null]);
        final errors = <Object>[];
        var ready = 0;
        await show(
          tester,
          editor(
            onError: (error, _) => errors.add(error),
            onReady: () => ready++,
          ),
        );
        for (var failed = 1; failed <= 2; failed++) {
          await pumpUntil(tester, () => retry.evaluate().isNotEmpty);
          expect(find.textContaining('unsupported_platform'), findsOneWidget);
          expect(errors, List.filled(failed, same(refused)));
          expect(reasons(), List.filled(failed, namesTheReason));
          await tester.tap(retry);
          await tester.pump();
        }

        await pumpUntil(tester, () => ready > 0);
        expect(ready, 1);
        expect(find.byKey(const Key('webview')), findsOneWidget);
        expect(webviews, hasLength(3));

        await show(tester, const SizedBox());
        expect(webviews.last.disposed, isTrue);
        // flutter_test checks this before tearDown runs.
        debugPrint = originalPrint;
      });

      testWidgets('offers Retry when the app onError throws', (tester) async {
        starts.addAll([refused, null]);
        var ready = 0;
        await show(
          tester,
          editor(
            onError: (_, _) => throw StateError('app bug in onError'),
            onReady: () => ready++,
          ),
        );
        await pumpUntil(tester, () => retry.evaluate().isNotEmpty);
        expect(retry, findsOneWidget);
        expect(tester.takeException(), isStateError);

        await tester.tap(retry);
        await pumpUntil(tester, () => ready > 0);
        expect(ready, 1);
        debugPrint = originalPrint;
      });
    });
  }

  for (final (name, open)
      in <(String, Future<(Widget, VoidCallback)> Function())>[
        (
          'MonacoEditor',
          () async {
            final controller = await MonacoController.create();
            await controller.whenReady;
            return (MonacoEditor(controller: controller), controller.dispose);
          },
        ),
        (
          'MonacoDiffEditor',
          () async {
            final controller = await MonacoDiffController.create();
            await controller.whenReady;
            return (
              MonacoDiffEditor(controller: controller),
              controller.dispose,
            );
          },
        ),
      ]) {
    group('$name with a controller of the app', () {
      late FakePlatformWebViewController webview;

      setUp(() {
        webview = FakePlatformWebViewController();
        PlatformWebViewFactory.debugCreateOverride = () => webview;
      });

      testWidgets('logs a start that fails after the boot', (tester) async {
        final (editor, dispose) = await open();
        webview.injectCommandFailure('updateOptions', message: 'page is gone');
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: editor)));
        await tester.pumpAndSettle();
        expect(find.textContaining('page is gone'), findsOneWidget);
        expect(reasons(), [contains('page is gone')]);
        dispose();
        debugPrint = originalPrint;
      });

      testWidgets('does not log that the app disposes it', (tester) async {
        final (editor, dispose) = await open();
        webview.autoRespond = false;
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: editor)));
        dispose();
        await tester.pumpAndSettle();
        expect(find.textContaining('MonacoDisposedError'), findsOneWidget);
        expect(reasons(), isEmpty);
        debugPrint = originalPrint;
      });
    });
  }

  test('a boot failure nobody awaits is logged once', () async {
    PlatformWebViewFactory.debugCreateOverride = () =>
        FakePlatformWebViewController()..emitPageReadyOnLoad = false;
    const readyTimeout = Duration(milliseconds: 10);
    final controller = await MonacoController.create(
      readyTimeout: readyTimeout,
    );
    final diff = await MonacoDiffController.create(readyTimeout: readyTimeout);
    await Future<void>.delayed(readyTimeout * 10);
    expect(console.where((line) => line.contains('did not report ready')), [
      contains('Monaco Editor'),
      contains('Monaco diff editor'),
    ]);
    controller.dispose();
    diff.dispose();
  });

  test('disposing before ready is not a failed start', () async {
    PlatformWebViewFactory.debugCreateOverride = () =>
        FakePlatformWebViewController()..emitPageReadyOnLoad = false;
    (await MonacoController.create()).dispose();
    (await MonacoDiffController.create()).dispose();
    await pumpEventQueue();
    expect(reasons(), isEmpty);
  });

  test('editor files that cannot be prepared are logged once', () async {
    await MonacoAssets.clearCache();
    final file = File('${support.path}/file')..writeAsStringSync('');
    PathProviderPlatform.instance = _FakePathProviderPlatform(file.path);
    await expectLater(
      Future.wait([MonacoController.create(), MonacoDiffController.create()]),
      throwsA(isA<FileSystemException>()),
    );
    expect(reasons(), [contains('FileSystemException')]);
  });
}
