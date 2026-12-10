# Changelog

## 0.1.0

- First release.
- Captures `print`, `printerr`, `push_warning`, `push_error`, script and shader errors (with script backtraces) via Godot's `Logger` API.
- Explicit API: `AppLogs.debug/info/warn/error/fatal(message, context)`.
- Global context, trace ids (defaults to a per-launch session id) and automatic game/engine/OS/GPU metadata.
- Batching, retries with exponential backoff, `Retry-After` support, rate limiting and an offline disk queue.
