/// Chromium launcher — spawns a Chromium process with remote-debugging
/// enabled and resolves the browser-level WebSocket URL.
///
/// Pure Dart: no `puppeteer`, no Node, no external library. Uses
/// `dart:io` (Process + HttpClient) + `web_socket_channel`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Return value of [ChromiumLauncher.spawn].
class ChromiumProcess {
  ChromiumProcess({
    required this.process,
    required this.wsUrl,
    required this.userDataDir,
    this.ownsProcess = true,
    this.ownsUserDataDir = true,
  });

  /// The spawned Chromium process. `null` when this launcher *attached* to an
  /// already-running Chrome over CDP (there is no child process to own).
  final Process? process;
  final String wsUrl;

  /// The profile directory in use. Empty for attach mode (unknown / owned by
  /// the user's running Chrome).
  final String userDataDir;

  /// Whether [ChromiumLauncher.close] may terminate [process]. False for
  /// attach mode — killing the user's own Chrome would be destructive.
  final bool ownsProcess;

  /// Whether [ChromiumLauncher.close] may delete [userDataDir]. False for a
  /// caller-supplied persistent profile or attach mode — deleting the user's
  /// real Chrome profile would be catastrophic.
  final bool ownsUserDataDir;
}

class ChromiumLauncher {
  ChromiumLauncher({
    this.executablePath,
    this.headless = true,
    this.extraArgs = const <String>[],
    this.userDataDir,
    this.attachEndpoint,
  });

  /// Attach to an already-running Chrome exposing a CDP endpoint instead of
  /// spawning a fresh process. [endpoint] is either a browser-level
  /// `webSocketDebuggerUrl` (`ws://host:port/devtools/browser/<id>`) or a
  /// `host:port` / bare `port` shorthand resolved via `/json/version`.
  ///
  /// This is the trusted path for SSO-gated sites: the user logs in normally
  /// (2FA / passkey / whatever) in their own Chrome started with
  /// `--remote-debugging-port=<port>`, and the agent attaches to reuse that
  /// authenticated session — rather than performing a login inside an
  /// automation-controlled browser, which providers like Google block.
  factory ChromiumLauncher.attach({required String endpoint}) =>
      ChromiumLauncher(attachEndpoint: endpoint);

  /// Explicit path to the Chromium/Chrome binary. When null, the launcher
  /// auto-discovers based on the OS (Applications/Chromium, which, etc).
  final String? executablePath;

  /// Launch headless by default; flip for Recorder/Selector picker flows.
  final bool headless;

  /// Additional Chromium CLI flags.
  final List<String> extraArgs;

  /// A caller-supplied persistent Chrome profile directory. When set, the
  /// launcher reuses this profile instead of creating a throwaway temp dir,
  /// so a session the user already established (e.g. a completed Google
  /// login) is carried into the automated browser. Treated as caller-owned:
  /// [close] never deletes it, and OS-keychain-dependent flags are relaxed so
  /// existing encrypted cookies stay readable.
  final String? userDataDir;

  /// When non-null, [browser] attaches to this running Chrome's CDP endpoint
  /// instead of spawning. See [ChromiumLauncher.attach].
  final String? attachEndpoint;

  ChromiumProcess? _current;

  /// Process-wide shared launcher; call [configure] to replace.
  static ChromiumLauncher? _shared;

  static ChromiumLauncher shared() => _shared ??= ChromiumLauncher();

  static void configure(ChromiumLauncher launcher) {
    _shared = launcher;
  }

  /// Return the currently active Chromium session, establishing it on first
  /// access — by attaching to a running Chrome when [attachEndpoint] is set,
  /// otherwise by spawning.
  Future<ChromiumProcess> browser() async {
    if (_current != null) return _current!;
    _current = attachEndpoint != null ? await _attach() : await _spawn();
    return _current!;
  }

  /// Release the current Chromium session. Idempotent.
  ///
  /// - Spawned + temp profile (default): kills the process and deletes the
  ///   throwaway profile.
  /// - Caller-supplied [userDataDir]: kills the spawned process but never
  ///   deletes the profile (`ownsUserDataDir == false`).
  /// - Attach mode: only disconnects — never kills the user's Chrome nor
  ///   touches its profile (`ownsProcess == false`).
  Future<void> close() async {
    final cur = _current;
    _current = null;
    if (cur == null) return;
    final proc = cur.process;
    if (cur.ownsProcess && proc != null) {
      try {
        proc.kill();
        await proc.exitCode.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            proc.kill(ProcessSignal.sigkill);
            return proc.exitCode;
          },
        );
      } on Object {
        // Process already exited — swallow.
      }
    }
    if (cur.ownsUserDataDir && cur.userDataDir.isNotEmpty) {
      try {
        final dir = Directory(cur.userDataDir);
        if (dir.existsSync()) await dir.delete(recursive: true);
      } on Object {/* best-effort */}
    }
  }

  Future<ChromiumProcess> _spawn() async {
    final path = executablePath ?? _findChromiumBinary();

    // Caller-supplied persistent profile is reused (and never deleted);
    // otherwise a throwaway temp dir is created and owned by us.
    final persistent = userDataDir != null;
    final profileDir = persistent
        ? userDataDir!
        : (await Directory.systemTemp.createTemp('mcp_browser_chromium_')).path;
    final args = <String>[
      '--remote-debugging-port=0',
      '--remote-debugging-address=127.0.0.1',
      '--user-data-dir=$profileDir',
      if (headless) '--headless=new',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-background-networking',
      '--disable-breakpad',
      '--disable-client-side-phishing-detection',
      '--disable-component-update',
      '--disable-default-apps',
      '--disable-dev-shm-usage',
      '--disable-extensions',
      '--disable-features=Translate',
      '--disable-hang-monitor',
      '--disable-sync',
      '--metrics-recording-only',
      '--no-pings',
      // OS-keychain-dependent flags are for throwaway temp profiles only.
      // Forcing them on a real profile would make the user's already-
      // established (encrypted-cookie) session unreadable — defeating reuse.
      if (!persistent) '--password-store=basic',
      if (!persistent) '--use-mock-keychain',
      ...extraArgs,
      'about:blank',
    ];

    final process = await Process.start(path, args);
    final portRegex =
        RegExp(r'DevTools listening on ws://[^:]+:(\d+)/devtools/browser/');
    final portCompleter = Completer<int>();
    late StreamSubscription<String> sub;
    sub = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((String line) {
      final match = portRegex.firstMatch(line);
      if (match != null && !portCompleter.isCompleted) {
        portCompleter.complete(int.parse(match.group(1)!));
        unawaited(sub.cancel());
      }
    });
    final port = await portCompleter.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        throw StateError(
          'Chromium did not report a DevTools port within 15 seconds. '
          'Check that the binary at `$path` is a recent Chromium build.',
        );
      },
    );

    final wsUrl = await _fetchBrowserWsUrl('127.0.0.1', port);
    return ChromiumProcess(
      process: process,
      wsUrl: wsUrl,
      userDataDir: profileDir,
      // Spawned process is always ours to kill; the profile is ours to delete
      // only when it is the throwaway temp dir.
      ownsUserDataDir: !persistent,
    );
  }

  /// Connect to an already-running Chrome's CDP endpoint. No process is
  /// spawned or owned; [close] only disconnects.
  Future<ChromiumProcess> _attach() async {
    final endpoint = attachEndpoint!.trim();
    final String wsUrl;
    if (endpoint.startsWith('ws://') || endpoint.startsWith('wss://')) {
      wsUrl = endpoint;
    } else {
      // `host:port` or bare `port` — resolve the browser ws url via HTTP.
      final String host;
      final int port;
      final colon = endpoint.lastIndexOf(':');
      if (colon >= 0) {
        host = endpoint.substring(0, colon).isEmpty
            ? '127.0.0.1'
            : endpoint.substring(0, colon);
        port = int.parse(endpoint.substring(colon + 1));
      } else {
        host = '127.0.0.1';
        port = int.parse(endpoint);
      }
      wsUrl = await _fetchBrowserWsUrl(host, port);
    }
    return ChromiumProcess(
      process: null,
      wsUrl: wsUrl,
      userDataDir: '',
      ownsProcess: false,
      ownsUserDataDir: false,
    );
  }

  Future<String> _fetchBrowserWsUrl(String host, int port) async {
    final client = HttpClient();
    try {
      final req =
          await client.getUrl(Uri.parse('http://$host:$port/json/version'));
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final wsUrl = json['webSocketDebuggerUrl'] as String?;
      if (wsUrl == null) {
        throw StateError('Chromium /json/version missing webSocketDebuggerUrl');
      }
      return wsUrl;
    } finally {
      client.close(force: true);
    }
  }

  static String _findChromiumBinary() {
    if (Platform.isMacOS) {
      const candidates = <String>[
        '/Applications/Chromium.app/Contents/MacOS/Chromium',
        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
        '/Applications/Google Chrome Beta.app/Contents/MacOS/Google Chrome Beta',
        '/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary',
      ];
      for (final p in candidates) {
        if (File(p).existsSync()) return p;
      }
    }
    if (Platform.isLinux) {
      for (final name in const <String>[
        'chromium',
        'chromium-browser',
        'google-chrome',
        'google-chrome-stable',
      ]) {
        final result = Process.runSync('which', <String>[name]);
        if (result.exitCode == 0) {
          final path = (result.stdout as String).trim();
          if (path.isNotEmpty) return path;
        }
      }
    }
    if (Platform.isWindows) {
      for (final p in const <String>[
        r'C:\Program Files\Google\Chrome\Application\chrome.exe',
        r'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe',
      ]) {
        if (File(p).existsSync()) return p;
      }
    }
    throw StateError(
      'Chromium not found. Set ChromiumLauncher(executablePath: ...) or '
      'install Chromium/Chrome and make it discoverable.',
    );
  }
}
