import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_monaco/src/assets/asset_storage_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.baseDir);

  final Directory baseDir;

  @override
  Future<String?> getApplicationSupportPath() async => baseDir.path;
}

const _base = 'pkg/monaco';
const _version = '9.9.9';

const _noSpace = FileSystemException(
  'writeFrom failed',
  'file.js',
  OSError('No space left on device', 28),
);

/// An asset bundle whose content is chosen per test and whose [load] can be
/// held at one key, to observe the cache while an extraction is mid-copy.
class _GatedSource implements MonacoAssetSource {
  _GatedSource(this.files, {this.failures = const {}});

  final Map<String, String> files;

  /// What [load] throws instead of returning the content of a file.
  final Map<String, Exception> failures;
  String? gatedKey;
  final Completer<void> reached = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<List<String>> listAssets() async =>
      files.keys.map((path) => '$_base/$path').toList();

  @override
  Future<Uint8List> load(String key) async {
    if (key == gatedKey) {
      reached.complete();
      await release.future;
    }
    final path = key.substring(_base.length + 1);
    if (failures[path] case final failure?) throw failure;
    return Uint8List.fromList(utf8.encode(files[path]!));
  }
}

/// Windows with a file inside [locked] open: renaming that directory is
/// refused [refusals] times, until the file is closed.
final class _LockedDirectory extends IOOverrides {
  _LockedDirectory(this.locked, {required this.refusals});

  final String locked;
  int refusals;

  @override
  Directory createDirectory(String path) {
    final directory = super.createDirectory(path);
    if (path != locked || refusals == 0) return directory;
    return _RefusesRename(directory, () => refusals--);
  }
}

class _RefusesRename extends Fake implements Directory {
  _RefusesRename(this._directory, this._onRefused);

  final Directory _directory;
  final void Function() _onRefused;

  @override
  bool existsSync() => _directory.existsSync();

  @override
  Future<Directory> rename(String newPath) async {
    _onRefused();
    throw PathAccessException(
      _directory.path,
      const OSError('Access is denied.', 5),
      'Rename failed',
    );
  }
}

Map<String, String> _bundle(String tag) => {
  'min/vs/loader.js': 'loader $tag',
  'min/vs/editor.js': 'editor $tag',
  'bridge/core.js': 'core $tag',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late PathProviderPlatform originalPlatform;
  late Directory supportDir;
  late String cacheRoot;
  late String target;

  setUp(() async {
    originalPlatform = PathProviderPlatform.instance;
    supportDir = await Directory.systemTemp.createTemp('fm_storage_test_');
    PathProviderPlatform.instance = _FakePathProviderPlatform(supportDir);
    cacheRoot = p.join(supportDir.path, 'cache');
    target = p.join(cacheRoot, 'monaco-$_version');
  });

  tearDown(() async {
    PathProviderPlatform.instance = originalPlatform;
    await supportDir.delete(recursive: true);
  });

  Future<void> extract(MonacoAssetSource source) => ensureMonacoAssetsReady(
    assetBaseDir: _base,
    cacheSubDir: 'cache',
    htmlFileName: 'index.html',
    monacoVersion: _version,
    source: source,
  );

  String read(String relative) =>
      File(p.join(target, relative)).readAsStringSync();

  bool complete() =>
      File(p.join(target, '.monaco_complete')).existsSync() &&
      read('.monaco_complete') == _version &&
      _bundle('').keys.every((f) => File(p.join(target, f)).existsSync());

  List<String> cacheEntries() =>
      Directory(cacheRoot).listSync().map((e) => p.basename(e.path)).toList()
        ..sort();

  group('asset extraction', () {
    test('never exposes a partially copied tree', () async {
      final source = _GatedSource(_bundle('new'))
        ..gatedKey = '$_base/min/vs/editor.js';
      final extraction = extract(source);
      await source.reached.future;

      // A WebView in another engine checks the sentinel and loads whatever
      // is there: mid-copy, the cache must hold nothing or a whole tree.
      expect(!Directory(target).existsSync() || complete(), isTrue);

      source.release.complete();
      await extraction;
      expect(complete(), isTrue);
      expect(read('min/vs/editor.js'), 'editor new');
      expect(cacheEntries(), ['monaco-$_version']);
    });

    test('keeps an invalid tree until its replacement is complete', () async {
      await Directory(p.join(target, 'min', 'vs')).create(recursive: true);
      File(p.join(target, 'min', 'vs', 'loader.js')).writeAsStringSync('old');
      File(p.join(target, '.monaco_complete')).writeAsStringSync('0.0.0');
      File(p.join(target, 'monaco_page.html')).writeAsStringSync('in use');

      final source = _GatedSource(_bundle('new'))
        ..gatedKey = '$_base/min/vs/editor.js';
      final extraction = extract(source);
      await source.reached.future;

      expect(read('min/vs/loader.js'), 'old');
      expect(read('monaco_page.html'), 'in use');

      source.release.complete();
      await extraction;
      expect(complete(), isTrue);
      expect(read('min/vs/loader.js'), 'loader new');
      expect(File(p.join(target, 'monaco_page.html')).existsSync(), isFalse);
      expect(cacheEntries(), ['monaco-$_version']);
    });

    test('does not rewrite a tree a concurrent extraction installed', () async {
      // Two engines start on a cold cache. The first to finish installs its
      // tree and its WebView starts reading it; the slower one must not
      // rewrite those files underneath it.
      final slow = _GatedSource(_bundle('slow'))
        ..gatedKey = '$_base/min/vs/loader.js';
      final slowExtraction = extract(slow);
      await slow.reached.future;

      await extract(_GatedSource(_bundle('fast')));
      expect(complete(), isTrue);
      expect(read('min/vs/loader.js'), 'loader fast');

      slow.release.complete();
      await slowExtraction;
      expect(read('min/vs/loader.js'), 'loader fast');
      expect(read('min/vs/editor.js'), 'editor fast');
      expect(cacheEntries(), ['monaco-$_version']);
    });

    test('names the files that could not be copied and why', () async {
      const noAccess = FileSystemException(
        'Cannot open file',
        'editor.js',
        OSError('Permission denied', 13),
      );
      final source = _GatedSource(
        _bundle('new'),
        failures: {'min/vs/editor.js': noAccess, 'bridge/core.js': _noSpace},
      );
      await expectLater(
        extract(source),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            '[MonacoAssets] Copy incomplete (1/3). Failures: 2. '
                '$_base/min/vs/editor.js: $noAccess; '
                '$_base/bridge/core.js: $_noSpace',
          ),
        ),
      );
    });

    test('stays short when many files could not be copied', () async {
      final files = {for (var i = 1; i <= 40; i++) 'min/vs/$i.js': ''};
      final source = _GatedSource(
        files,
        failures: {for (final file in files.keys) file: _noSpace},
      );
      await expectLater(
        extract(source),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            '[MonacoAssets] Copy incomplete (0/40). Failures: 40. '
                '$_base/min/vs/1.js: $_noSpace; '
                '$_base/min/vs/2.js: $_noSpace; '
                '$_base/min/vs/3.js: $_noSpace; '
                'and 37 more',
          ),
        ),
      );
    });

    group('over an old tree with a file open on Windows', () {
      late File loader;

      setUp(() {
        loader = File(p.join(target, 'min', 'vs', 'loader.js'))
          ..createSync(recursive: true)
          ..writeAsStringSync('old');
      });

      Future<void> extractWith({required int refusals}) => runZoned(
        () => IOOverrides.runWithIOOverrides(
          () => extract(_GatedSource(_bundle('new'))),
          _LockedDirectory(target, refusals: refusals),
        ),
        // Skips the waits between the attempts.
        zoneSpecification: ZoneSpecification(
          createTimer: (_, parent, zone, _, callback) =>
              parent.createTimer(zone, Duration.zero, callback),
        ),
      );

      test('says what keeps that tree from being replaced', () async {
        await expectLater(
          extractWith(refusals: 100),
          throwsA(
            isA<FileSystemException>()
                .having((error) => error.path, 'path', target)
                .having(
                  (error) => error.osError?.message,
                  'reason',
                  'Access is denied.',
                ),
          ),
        );
        expect(loader.readAsStringSync(), 'old');
        expect(cacheEntries(), ['monaco-$_version']);
      });

      test(
        'replaces it when the file is closed during the last wait',
        () async {
          await extractWith(refusals: 7);
          expect(complete(), isTrue);
          expect(loader.readAsStringSync(), 'loader new');
          expect(cacheEntries(), ['monaco-$_version']);
        },
      );
    });

    test('removes trees abandoned by an earlier crash', () async {
      final abandoned = Directory(
        p.join(cacheRoot, 'monaco-$_version.retired-123'),
      )..createSync(recursive: true);
      await extract(_GatedSource(_bundle('new')));
      expect(abandoned.existsSync(), isFalse);
      expect(cacheEntries(), ['monaco-$_version']);
    });
  });

  group('bridge refresh', () {
    Future<void> refresh(Map<String, String> files) =>
        refreshMonacoBridgeAssets(
          assetBaseDir: _base,
          cacheSubDir: 'cache',
          monacoVersion: _version,
          source: _GatedSource(files),
        );

    test('replaces a file without rewriting it in place', () async {
      final core = File(p.join(target, 'bridge', 'core.js'))
        ..createSync(recursive: true)
        ..writeAsStringSync('core old');
      // A WebView that opened the previous file must keep reading it whole;
      // an in-place write truncates the very file it is reading.
      final reader = await core.open();
      try {
        await refresh({'bridge/core.js': 'core new'});
        expect(core.readAsStringSync(), 'core new');
        await reader.setPosition(0);
        expect(utf8.decode(await reader.read(64)), 'core old');
      } finally {
        await reader.close();
      }
      expect(
        Directory(p.join(target, 'bridge')).listSync().map((e) => e.path),
        [core.path],
      );
    }, skip: Platform.isWindows ? 'POSIX rename semantics' : null);

    test('leaves unchanged files untouched', () async {
      final core = File(p.join(target, 'bridge', 'core.js'))
        ..createSync(recursive: true)
        ..writeAsStringSync('core same');
      final past = DateTime(2020);
      core.setLastModifiedSync(past);

      await refresh({'bridge/core.js': 'core same'});
      expect(core.lastModifiedSync(), past);
    });
  });

  group('writeFileAtomically', () {
    test('writes, replaces, and skips identical content', () async {
      final path = p.join(supportDir.path, 'dir', 'page.html');
      expect(await writeFileAtomically(path, utf8.encode('one')), isTrue);
      expect(File(path).readAsStringSync(), 'one');
      expect(await writeFileAtomically(path, utf8.encode('two')), isTrue);
      expect(File(path).readAsStringSync(), 'two');
      expect(await writeFileAtomically(path, utf8.encode('two')), isFalse);
      expect(
        Directory(p.dirname(path)).listSync().map((e) => p.basename(e.path)),
        ['page.html'],
      );
    });
  });

  group('clearMonacoAssetCache', () {
    test('removes the tree and leaves nothing behind', () async {
      await extract(_GatedSource(_bundle('new')));
      await clearMonacoAssetCache(
        assetBaseDir: _base,
        cacheSubDir: 'cache',
        monacoVersion: _version,
      );
      expect(cacheEntries(), isEmpty);
    });

    test(
      'a clear that stops partway leaves no tree that passes as complete',
      () async {
        await extract(_GatedSource(_bundle('old')));
        // The rename aside is refused (on Windows: a file inside is open),
        // so the tree is deleted in place, and that delete stops partway.
        final vs = p.join(target, 'min', 'vs');
        Process.runSync('chmod', ['a-w', cacheRoot, vs]);
        try {
          final probe = File(p.join(cacheRoot, 'probe'));
          try {
            probe.writeAsStringSync('');
            probe.deleteSync();
            markTestSkipped('Permissions are not enforced for this user.');
            return;
          } on FileSystemException {
            // Expected: the cache root is read-only.
          }
          await expectLater(
            clearMonacoAssetCache(
              assetBaseDir: _base,
              cacheSubDir: 'cache',
              monacoVersion: _version,
            ),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          Process.runSync('chmod', ['u+w', cacheRoot, vs]);
        }

        // What is left is not accepted: the next extraction replaces it.
        await extract(_GatedSource(_bundle('new')));
        expect(complete(), isTrue);
        expect(read('min/vs/editor.js'), 'editor new');
      },
      skip: Platform.isWindows ? 'POSIX permissions' : null,
    );
  });
}
