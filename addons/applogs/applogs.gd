extends Node
## AppLogs for Godot: send your game's logs to https://app-logs.com
##
## Registered as the `AppLogs` autoload by the plugin. Configure it in
## Project Settings (applogs/*), with environment variables
## (APPLOGS_API_KEY, APPLOGS_ENDPOINT) or from code with AppLogs.configure().
##
## Protocol (same as the JavaScript SDK):
##   1. POST {endpoint} with the x-api-key header -> {"success": true, "ingestUrl": "..."}
##   2. POST {ingestUrl} with a JSON array of log entries.

const VERSION := "0.1.0"
const SOURCE := "godot-sdk"
const MAX_MESSAGE_LENGTH := 10000
const MAX_BATCH := 100
const MAX_PERSISTED := 1000
const INGEST_URL_TTL_MSEC := 3600 * 1000
const QUEUE_FILE := "user://applogs_queue.jsonl"
const LEVEL_RANK := {"debug": 0, "info": 1, "warn": 2, "error": 3, "fatal": 4}
const NON_RETRYABLE := [400, 401, 403, 404]

const CaptureLogger := preload("res://addons/applogs/capture_logger.gd")

## Emitted when a batch was delivered.
signal flushed(count: int)
## Emitted when a batch could not be delivered (after all retries).
signal error_occurred(message: String, batch_size: int)

var api_key := ""
var endpoint := ""
var min_level := "info"
var capture_output := true
var enable_in_editor := false
var batch_size := 20
var flush_interval := 5.0
var max_retries := 3
var retry_delay := 1.0
var max_queue_size := 2000
var max_logs_per_second := 50
var persist_offline := true
var request_timeout := 15.0

var enabled := false
var last_error := ""

var _mutex := Mutex.new()
var _queue: Array[Dictionary] = []
var _context := {}
var _trace_id := ""
var _session_id := ""
var _environment := "release"
var _base_meta := {}
var _tokens := 0.0
var _tokens_at := 0
var _dropped := 0
var _overflow := 0

var _logger: Logger
var _http: HTTPRequest
var _timer := 0.0
var _sending := false
var _ingest_url := ""
var _ingest_url_at := 0
var _retry_at := 0
var _failures := 0
var _persisted_pending := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_load_settings()
	if api_key != "" and endpoint != "":
		start()


## Apply options from a Dictionary and start. Keys match the property names:
## api_key, endpoint, min_level, capture_output, enable_in_editor, batch_size,
## flush_interval, max_retries, retry_delay, max_queue_size, max_logs_per_second,
## persist_offline.
func configure(options: Dictionary) -> void:
	for key in options:
		if key in self and key != "enabled":
			set(key, options[key])
	start()


func start() -> void:
	if enabled:
		stop()
	if api_key == "" or endpoint == "":
		last_error = "AppLogs: api_key and endpoint are required"
		return
	if OS.has_feature("editor") and not enable_in_editor:
		return
	if not LEVEL_RANK.has(min_level):
		min_level = "info"
	_session_id = Crypto.new().generate_random_bytes(8).hex_encode()
	_environment = "editor" if OS.has_feature("editor") else ("debug" if OS.is_debug_build() else "release")
	_base_meta = _build_base_meta()
	_tokens = float(max_logs_per_second)
	_tokens_at = Time.get_ticks_msec()
	if _http == null:
		_http = HTTPRequest.new()
		_http.timeout = request_timeout
		add_child(_http)
	enabled = true
	if capture_output and _logger == null:
		_logger = CaptureLogger.new()
		_logger.sink = _capture
		OS.add_logger(_logger)
	_load_persisted()


## Stop capturing and sending. Pending logs are saved to disk (if persist_offline).
func stop() -> void:
	enabled = false
	if _logger != null:
		OS.remove_logger(_logger)
		_logger = null
	_save_queue_to_disk()


# ---------------------------------------------------------------- public API

func debug(message: String, context: Dictionary = {}) -> void:
	log_message("debug", message, context)


func info(message: String, context: Dictionary = {}) -> void:
	log_message("info", message, context)


func warn(message: String, context: Dictionary = {}) -> void:
	log_message("warn", message, context)


func error(message: String, context: Dictionary = {}) -> void:
	log_message("error", message, context)


func fatal(message: String, context: Dictionary = {}) -> void:
	log_message("fatal", message, context)


func log_message(level: String, message: String, context: Dictionary = {}) -> void:
	_enqueue(level, message, context, {})


## Global context sent with every log (e.g. player id, level name, build number).
func set_context(context: Dictionary) -> void:
	_mutex.lock()
	_context = _safe(context) as Dictionary
	_mutex.unlock()


func add_context(context: Dictionary) -> void:
	_mutex.lock()
	_context.merge(_safe(context) as Dictionary, true)
	_mutex.unlock()


func remove_context(keys: Array) -> void:
	_mutex.lock()
	for k in keys:
		_context.erase(str(k))
	_mutex.unlock()


func clear_context() -> void:
	set_context({})


func get_context() -> Dictionary:
	_mutex.lock()
	var c := _context.duplicate(true)
	_mutex.unlock()
	return c


## Group logs under a custom trace id (defaults to a per-launch session id).
func set_trace_id(trace_id: String) -> void:
	_trace_id = trace_id.substr(0, 255)


func get_session_id() -> String:
	return _session_id


func get_status() -> Dictionary:
	_mutex.lock()
	var queued := _queue.size()
	_mutex.unlock()
	return {"enabled": enabled, "queued": queued, "sending": _sending, "last_error": last_error, "session_id": _session_id}


## Send queued logs now. Awaitable: `await AppLogs.flush()`.
func flush() -> void:
	if not enabled or _sending:
		return
	var batch := _take_batch()
	if batch.is_empty():
		return
	_sending = true
	_timer = 0.0
	var result := await _deliver(batch)
	_sending = false
	if result.ok:
		_failures = 0
		last_error = ""
		flushed.emit(batch.size())
		if _persisted_pending:
			_load_persisted()
	else:
		_failures += 1
		last_error = result.error
		_retry_at = Time.get_ticks_msec() + int(min(60000.0, 5000.0 * pow(2.0, _failures - 1)))
		_persist_batch(batch)
		error_occurred.emit(result.error, batch.size())


# ------------------------------------------------------------------ internals

func _load_settings() -> void:
	api_key = _setting("applogs/api_key", api_key)
	endpoint = _setting("applogs/endpoint", endpoint)
	min_level = _setting("applogs/min_level", min_level)
	capture_output = _setting("applogs/capture_output", capture_output)
	enable_in_editor = _setting("applogs/enable_in_editor", enable_in_editor)
	batch_size = _setting("applogs/batch_size", batch_size)
	flush_interval = _setting("applogs/flush_interval", flush_interval)
	max_logs_per_second = _setting("applogs/max_logs_per_second", max_logs_per_second)
	persist_offline = _setting("applogs/persist_offline", persist_offline)
	if OS.get_environment("APPLOGS_API_KEY") != "":
		api_key = OS.get_environment("APPLOGS_API_KEY")
	if OS.get_environment("APPLOGS_ENDPOINT") != "":
		endpoint = OS.get_environment("APPLOGS_ENDPOINT")


func _setting(name: String, fallback: Variant) -> Variant:
	return ProjectSettings.get_setting(name, fallback)


func _process(delta: float) -> void:
	if not enabled or _sending:
		return
	_timer += delta
	if Time.get_ticks_msec() < _retry_at:
		return
	_mutex.lock()
	var queued := _queue.size()
	_mutex.unlock()
	if queued > 0 and (_timer >= flush_interval or queued >= batch_size):
		flush()


func _exit_tree() -> void:
	stop()


func _notification(what: int) -> void:
	# Mobile: the OS may kill the app while it is in the background.
	if what == NOTIFICATION_APPLICATION_PAUSED or what == NOTIFICATION_WM_CLOSE_REQUEST:
		if enabled:
			_save_queue_to_disk()


## Called by the capture logger (any thread).
func _capture(level: String, message: String, details: Dictionary) -> void:
	_enqueue(level, message.strip_edges(false, true), {}, details)


func _enqueue(level: String, message: String, local_context: Dictionary, details: Dictionary) -> void:
	if not enabled or message == "":
		return
	if not LEVEL_RANK.has(level):
		level = "info"
	if LEVEL_RANK[level] < LEVEL_RANK[min_level]:
		return
	if message.length() > MAX_MESSAGE_LENGTH:
		message = message.substr(0, MAX_MESSAGE_LENGTH - 1) + "…"
	var timestamp := _now_iso()
	var local: Dictionary = _safe(local_context)
	var extra: Dictionary = _safe(details)
	_mutex.lock()
	if max_logs_per_second > 0:
		var now := Time.get_ticks_msec()
		_tokens = minf(float(max_logs_per_second), _tokens + float(now - _tokens_at) / 1000.0 * max_logs_per_second)
		_tokens_at = now
		if _tokens < 1.0:
			_dropped += 1
			_mutex.unlock()
			return
		_tokens -= 1.0
	var ctx := _context.duplicate(true)
	ctx.merge(local, true)
	var meta := _base_meta.duplicate(true)
	meta.merge(extra, true)
	_queue.append(_entry(level, message, timestamp, ctx, meta))
	while _queue.size() > max_queue_size:
		_queue.pop_front()
		_overflow += 1
	_mutex.unlock()


func _entry(level: String, message: String, timestamp: String, ctx: Dictionary, meta: Dictionary) -> Dictionary:
	return {
		"level": level,
		"message": message,
		"timestamp": timestamp,
		"source": SOURCE,
		"traceId": _trace_id if _trace_id != "" else _session_id,
		"metadata": {
			"context": ctx,
			"sdk": {"version": VERSION, "environment": _environment},
			"log_metadata": meta,
		},
	}


func _take_batch() -> Array[Dictionary]:
	_mutex.lock()
	if _dropped > 0 or _overflow > 0:
		var parts: Array[String] = []
		if _dropped > 0:
			parts.append("%d dropped by the rate limit (%d/s)" % [_dropped, max_logs_per_second])
		if _overflow > 0:
			parts.append("%d dropped because the queue was full" % _overflow)
		_queue.append(_entry("warn", "AppLogs: " + ", ".join(parts), _now_iso(), {}, _base_meta.duplicate(true)))
		_dropped = 0
		_overflow = 0
	var n := mini(_queue.size(), MAX_BATCH)
	var batch: Array[Dictionary] = []
	batch.assign(_queue.slice(0, n))
	_queue = _queue.slice(n)
	_mutex.unlock()
	return batch


func _deliver(batch: Array[Dictionary]) -> Dictionary:
	var body := JSON.stringify(batch)
	var last := {"ok": false, "code": 0, "error": "unknown error"}
	for attempt in range(1, max_retries + 1):
		var url := await _resolve_ingest_url()
		if url != "":
			last = await _request(url, body)
			if last.ok:
				return last
		else:
			last = {"ok": false, "code": _last_resolve_code, "error": _last_resolve_error}
		if last.code in NON_RETRYABLE:
			_ingest_url = ""
			return last
		if attempt < max_retries:
			var wait := retry_delay * pow(2.0, attempt - 1)
			if last.code == 429 and last.get("retry_after", 0.0) > 0.0:
				wait = last.retry_after
			await get_tree().create_timer(wait).timeout
	return last


var _last_resolve_code := 0
var _last_resolve_error := ""


func _resolve_ingest_url() -> String:
	if _ingest_url != "" and Time.get_ticks_msec() - _ingest_url_at < INGEST_URL_TTL_MSEC:
		return _ingest_url
	var res := await _request(endpoint, "")
	if not res.ok:
		_last_resolve_code = res.code
		_last_resolve_error = "could not resolve ingest url: " + res.error
		return ""
	var data: Variant = JSON.parse_string(res.body)
	if typeof(data) != TYPE_DICTIONARY or not data.get("success", false) or str(data.get("ingestUrl", "")) == "":
		_last_resolve_code = 400
		_last_resolve_error = "invalid endpoint response (missing ingestUrl)"
		return ""
	_ingest_url = str(data.ingestUrl)
	_ingest_url_at = Time.get_ticks_msec()
	return _ingest_url


func _request(url: String, body: String) -> Dictionary:
	var headers := PackedStringArray(["Content-Type: application/json", "x-api-key: " + api_key])
	if not OS.has_feature("web"):
		headers.append("User-Agent: app-logs.com Godot SDK/" + VERSION)
	var err := _http.request(url, headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		return {"ok": false, "code": 0, "error": "request failed to start (%s)" % error_string(err)}
	var out: Array = await _http.request_completed
	var code: int = out[1]
	var ok: bool = out[0] == HTTPRequest.RESULT_SUCCESS and code >= 200 and code < 300
	var text: String = (out[3] as PackedByteArray).get_string_from_utf8()
	var retry_after := 0.0
	for h in (out[2] as PackedStringArray):
		if h.to_lower().begins_with("retry-after:"):
			retry_after = h.get_slice(":", 1).strip_edges().to_float()
	var message := "HTTP %d" % code if out[0] == HTTPRequest.RESULT_SUCCESS else "network error (result %d)" % out[0]
	return {"ok": ok, "code": code, "body": text, "error": message, "retry_after": retry_after}


# ----------------------------------------------------------- offline storage

func _persist_batch(batch: Array[Dictionary]) -> void:
	if not persist_offline or batch.is_empty():
		return
	var existing := _read_persisted()
	existing.append_array(batch)
	if existing.size() > MAX_PERSISTED:
		existing = existing.slice(existing.size() - MAX_PERSISTED)
	_write_persisted(existing)
	_persisted_pending = true


func _save_queue_to_disk() -> void:
	if not persist_offline:
		return
	_mutex.lock()
	var pending := _queue.duplicate()
	_queue.clear()
	_mutex.unlock()
	if pending.is_empty():
		return
	var typed: Array[Dictionary] = []
	typed.assign(pending)
	_persist_batch(typed)


func _load_persisted() -> void:
	_persisted_pending = false
	var stored := _read_persisted()
	if stored.is_empty():
		return
	DirAccess.remove_absolute(ProjectSettings.globalize_path(QUEUE_FILE))
	_mutex.lock()
	stored.append_array(_queue)
	_queue.clear()
	_queue.assign(stored.slice(maxi(0, stored.size() - max_queue_size)))
	_mutex.unlock()


func _read_persisted() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	if not FileAccess.file_exists(QUEUE_FILE):
		return out
	var f := FileAccess.open(QUEUE_FILE, FileAccess.READ)
	if f == null:
		return out
	while not f.eof_reached():
		var line := f.get_line()
		if line == "":
			continue
		var parsed: Variant = JSON.parse_string(line)
		if typeof(parsed) == TYPE_DICTIONARY:
			out.append(parsed)
	return out


func _write_persisted(entries: Array[Dictionary]) -> void:
	var f := FileAccess.open(QUEUE_FILE, FileAccess.WRITE)
	if f == null:
		return
	for e in entries:
		f.store_line(JSON.stringify(e))


# ------------------------------------------------------------------- helpers

func _build_base_meta() -> Dictionary:
	var meta := {
		"platform": "godot",
		"engine_version": Engine.get_version_info().get("string", ""),
		"os": OS.get_name(),
		"build": _environment,
		"game": str(ProjectSettings.get_setting("application/config/name", "")),
		"game_version": str(ProjectSettings.get_setting("application/config/version", "")),
		"session_id": _session_id,
	}
	var gpu := RenderingServer.get_video_adapter_name()
	if gpu != "":
		meta["gpu"] = gpu
	return meta


func _now_iso() -> String:
	var t := Time.get_unix_time_from_system()
	var secs := int(t)
	return "%s.%03dZ" % [Time.get_datetime_string_from_unix_time(secs), int((t - secs) * 1000.0)]


## Convert any Variant tree into something JSON can carry.
func _safe(value: Variant, depth := 0) -> Variant:
	match typeof(value):
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_STRING:
			return value
		TYPE_FLOAT:
			return value if is_finite(value) else str(value)
		TYPE_DICTIONARY:
			var out := {}
			if depth > 6:
				return out
			for k in value:
				out[str(k)] = _safe(value[k], depth + 1)
			return out
		TYPE_ARRAY:
			var arr := []
			if depth > 6:
				return arr
			for v in value:
				arr.append(_safe(v, depth + 1))
			return arr
		_:
			return str(value)
