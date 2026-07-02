/// TEST — ChromiumLauncher session sources: persistent profile + CDP attach.
///
/// Covers the launch-layer additions that let an agent *reuse* an
/// already-authenticated session instead of performing an SSO login inside an
/// automation-controlled browser (which providers like Google block):
///   A. caller-supplied persistent `userDataDir` (never deleted on close)
///   B. `ChromiumLauncher.attach` (never spawns / kills / deletes)
///
/// The attach-with-`ws://` cases are pure unit tests (no network, no Chrome).
/// The spawn cases are integration tests that launch real Chrome and are
/// skipped when no Chrome binary is present.
library;

import 'dart:io';

import 'package:mcp_browser/mcp_browser.dart';
import 'package:test/test.dart';

String? _findChrome() {
  const candidates = <String>[
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
  ];
  for (final p in candidates) {
    if (File(p).existsSync()) return p;
  }
  for (final name in const <String>[
    'google-chrome',
    'chromium',
    'chromium-browser',
  ]) {
    final r = Process.runSync('which', <String>[name]);
    if (r.exitCode == 0 && (r.stdout as String).trim().isNotEmpty) {
      return (r.stdout as String).trim();
    }
  }
  return null;
}

void main() {
  group('attach mode (unit — no spawn, no network)', () {
    test('ws:// endpoint passes through and owns nothing', () async {
      final launcher = ChromiumLauncher.attach(
        endpoint: 'ws://127.0.0.1:9222/devtools/browser/abc-123',
      );
      final session = await launcher.browser();

      expect(
        session.wsUrl,
        equals('ws://127.0.0.1:9222/devtools/browser/abc-123'),
      );
      // Attach never has a child process and must never claim ownership.
      expect(session.process, isNull);
      expect(session.ownsProcess, isFalse);
      expect(session.ownsUserDataDir, isFalse);
      expect(session.userDataDir, isEmpty);
    });

    test('close() on an attached session is a safe no-op (no throw)', () async {
      final launcher = ChromiumLauncher.attach(
        endpoint: 'wss://example.test/devtools/browser/xyz',
      );
      await launcher.browser();
      // Must not attempt to kill a process or delete a directory.
      await launcher.close();
      // Idempotent.
      await launcher.close();
    });

    test('browser() caches the attached session', () async {
      final launcher = ChromiumLauncher.attach(
        endpoint: 'ws://127.0.0.1:9222/devtools/browser/id',
      );
      final a = await launcher.browser();
      final b = await launcher.browser();
      expect(identical(a, b), isTrue);
    });
  });

  group('spawn session sources (integration — real Chrome)', () {
    final chrome = _findChrome();

    test(
      'caller-supplied persistent profile is NOT deleted on close',
      () async {
        final profile = await Directory.systemTemp.createTemp(
          'mcp_browser_persist_test_',
        );
        // Marker file proves the directory survives close().
        final marker = File('${profile.path}/marker.txt')
          ..writeAsStringSync('x');

        final launcher = ChromiumLauncher(
          executablePath: chrome,
          userDataDir: profile.path,
        );
        final session = await launcher.browser();
        expect(
          session.ownsUserDataDir,
          isFalse,
          reason: 'caller-owned profile must not be owned by the launcher',
        );
        expect(session.userDataDir, equals(profile.path));
        await launcher.close();

        expect(
          profile.existsSync(),
          isTrue,
          reason: 'close() must never delete a caller-supplied profile',
        );
        expect(marker.existsSync(), isTrue);

        await profile.delete(recursive: true); // test cleanup (ours here)
      },
      skip: chrome == null ? 'no Chrome binary' : false,
    );

    test(
      'default throwaway temp profile IS deleted on close',
      () async {
        final launcher = ChromiumLauncher(executablePath: chrome);
        final session = await launcher.browser();
        final dir = session.userDataDir;
        expect(session.ownsUserDataDir, isTrue);
        expect(Directory(dir).existsSync(), isTrue);
        await launcher.close();
        expect(
          Directory(dir).existsSync(),
          isFalse,
          reason: 'a launcher-owned temp profile should be cleaned up',
        );
      },
      skip: chrome == null ? 'no Chrome binary' : false,
    );
  });
}
