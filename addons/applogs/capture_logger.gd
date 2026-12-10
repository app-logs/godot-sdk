extends Logger
## Forwards everything the engine logs (print, printerr, push_warning, push_error,
## script and shader errors) to a callable. Godot may call these methods from any
## thread, so the sink must be thread-safe.

var sink: Callable


func _log_message(message: String, error: bool) -> void:
	if sink.is_valid():
		sink.call("error" if error else "info", message, {})


func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
	if not sink.is_valid():
		return
	var level := "warn" if error_type == ERROR_TYPE_WARNING else "error"
	var text := rationale if rationale != "" else code
	var details := {"file": file, "line": line, "function": function}
	if error_type == ERROR_TYPE_SCRIPT:
		details["kind"] = "script"
	elif error_type == ERROR_TYPE_SHADER:
		details["kind"] = "shader"
	var frames: Array[String] = []
	for bt in script_backtraces:
		if bt != null and not bt.is_empty():
			frames.append(bt.format())
	if not frames.is_empty():
		details["stack"] = "\n".join(frames)
	sink.call(level, text, details)
