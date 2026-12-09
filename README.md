<!-- tasalio:header -->
<p align="center">
  <a href="https://tasalio.com" target="_blank">
    <picture>
      <source srcset="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/logo-white.svg" media="(prefers-color-scheme: dark)" />
      <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/logo.svg" alt="Tasalio" width="260" />
    </picture>
  </a>
</p>
<p align="center">Your whole product, run from your coding agent.</p>
<p align="center">
  <a href="https://github.com/tasalio/flutter/actions/workflows/ci.yml"><img src="https://github.com/tasalio/flutter/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/tasalio/flutter/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-0E9F5B" alt="MIT licence" /></a>
</p>

# What's Tasalio?

Tasalio is error tracking, session replay, logs, traces, product and web analytics, and uptime checks in one place, built for your coding agent to read and act on. Claude Code, Cursor or Codex connects to the [Tasalio MCP server](https://tasalio.com/docs/mcp), reads the errors, sessions, logs, traces and events of the same users, and writes the fix. After the release, Tasalio checks whether the error came back. Hosted in Gravelines, France.

<p align="center">
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/errors.png" width="270" alt="An error with the line that broke" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/logs.png" width="270" alt="Logs" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/traces.png" width="270" alt="Traces" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/web-analytics.png" width="270" alt="Web analytics" />
  <img src="https://raw.githubusercontent.com/tasalio/flutter/main/.github/readme/overview.png" width="270" alt="A project at a glance" />
</p>

## Official Tasalio SDKs

- [JavaScript](https://github.com/tasalio/js): browser, React, Vue, Angular, Node.js, Next.js, Nuxt, SvelteKit, Astro, TanStack Start, React Router, Bun, Deno, Cloudflare Workers
- [React Native and Expo](https://github.com/tasalio/js/tree/main/packages/react-native): iOS, Android and the web
- [PHP](https://github.com/tasalio/php): Laravel, Symfony, plain PHP
- [Python](https://github.com/tasalio/python): Django, FastAPI, Flask, Celery
- [Ruby](https://github.com/tasalio/ruby): Rails, Sidekiq, Sinatra
- [Go](https://github.com/tasalio/go): net/http, Chi, Gin, Echo, Fiber
- [Rust](https://github.com/tasalio/rust): Axum, Actix, tower, tracing
- [Flutter](https://github.com/tasalio/flutter): iOS, Android, web and desktop
- [CLI and bundler plugins](https://github.com/tasalio/cli): Vite, webpack, Rollup, esbuild, Rspack, Turbopack, Metro
- [Coding agents](https://github.com/tasalio/agent): Claude Code, Cursor, Codex

# Official Tasalio SDK for Flutter
<!-- /tasalio:header -->

| Package | For |
| --- | --- |
| [`tasalio_flutter`](tasalio_flutter) | Flutter on Android, iOS, the web, macOS, Windows and Linux: errors, events, screens, sessions and an offline queue |
| [`tasalio_http`](tasalio_http) | `package:http`: trace headers on requests to your own API, and a breadcrumb for every request |
| [`tasalio_dio`](tasalio_dio) | dio: the same, as an interceptor |

Every package follows the [Tasalio SDK spec](https://github.com/tasalio/spec).

## Development

```sh
cd tasalio_flutter
flutter pub get
flutter test      # unit tests, the spec fixtures and fault injection
```

## License

MIT

<!-- tasalio:footer -->
# Resources

- [Documentation](https://tasalio.com/docs)
- [Connect your coding agent](https://tasalio.com/docs/mcp)
- [The wire format](https://tasalio.com/api.md)
- [How every Tasalio SDK behaves](https://github.com/tasalio/spec)
- [Bug tracker](https://github.com/tasalio/flutter/issues)
<!-- /tasalio:footer -->
