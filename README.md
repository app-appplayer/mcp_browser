# MCP Browser

Universal Web Automation Backbone for MCP. Drives headless browsers directly through CDP (Chrome DevTools Protocol) with authenticated sessions, structured search, crawling, and DOM extraction. Implements the 4-Primitive Contract from `mcp_bundle`.

## Components

- **Engine** — direct CDP browser engine implementations.
- **Context** — browser context lifecycle and isolation.
- **Auth profile** — authenticated-session storage and reuse.
- **Search / Download / Extraction templates** — structured operations on top of the engine.
- **Audit** — pluggable audit sinks (file, KV) and audit trail.
- **Policy** — policy engine governing what operations are permitted.
- **Registry** — auth profile store, context registry, engine registry.
- **Browser-specific ports** — `BrowserEnginePort`, `BrowserContextPort`, `BrowserAuthProfilePort`, `BrowserSearchPort`, `BrowserDownloadPort`, `BrowserExtractionTemplatePort`, `BrowserPolicyPort`, `BrowserAuditPort`.

## Quick Start

Register an engine, build a runtime, acquire a context, then act on it and read
it back. The engine here is Chrome over the DevTools Protocol.

```dart
import 'dart:io';

import 'package:mcp_browser/mcp_browser.dart';

Future<void> main() async {
  // One CDP connection shared by the engine and its context port.
  final connection = CdpConnection();
  final engines = EngineRegistry()
    ..register('chrome',
        engine: CdpEngine(connection: connection),
        context: CdpContextPort(connection: connection));
  final policy = PolicyEngine.defaults();
  final runtime = BrowserRuntime(
    engines: engines,
    contexts: ContextRegistry(engines: engines, policy: policy),
    policy: policy,
    audit: AuditTrail(sink: InMemoryAuditSink(), bufferSize: 100),
  );

  try {
    final handle = await runtime.contexts
        .acquire(const BrowserContextSpec(tenantId: 'demo'));
    await runtime.execute(
        handle.contextId, BrowserAction.navigate('https://example.com'));
    final text = await runtime.read(handle.contextId, BrowserReadSpec.text());
    final title = await runtime.execute(
        handle.contextId, BrowserAction.evalJs('document.title'));
    // `output` is structured; `evalJs` puts the script's value under `result`.
    stdout.writeln('${title.output?['result']}: ${text.body}');
  } finally {
    await connection.close();
  }
}
```

## Learn more

- **Samples** — runnable examples: [github.com/makemind-academy](https://github.com/makemind-academy)
- **Lessons** — step-by-step courses: [academy.makemind.dev](https://academy.makemind.dev)
- **Magazine** — articles and case studies: [makemind.dev](https://makemind.dev)

## Support

- [Issue Tracker](https://github.com/app-appplayer/mcp_browser/issues)
- [Discussions](https://github.com/app-appplayer/mcp_browser/discussions)

## License

MIT — see [LICENSE](LICENSE).
