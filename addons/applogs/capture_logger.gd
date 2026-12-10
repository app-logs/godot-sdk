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
	# Engine fields kept separate: the message alone merges them.
	if rationale != "":
		details["rationale"] = rationale
	if code != "":
		details["code"] = code
	match error_type:
		ERROR_TYPE_ERROR:
			details["error_type"] = "error"
		ERROR_TYPE_WARNING:
			details["error_type"] = "warning"
		ERROR_TYPE_SCRIPT:
			details["error_type"] = "script"
			details["kind"] = "script"
		ERROR_TYPE_SHADER:
			details["error_type"] = "shader"
			details["kind"] = "shader"
	var frames: Array[String] = []
	var structured: Array[Dictionary] = []
	for bt in script_backtraces:
		if bt == null or bt.is_empty():
			continue
		frames.append(bt.format())
		if structured.is_empty():
			for i in bt.get_frame_count():
				structured.append({
					"function": bt.get_frame_function(i),
					"file": bt.get_frame_file(i),
					"line": bt.get_frame_line(i),
				})
	if not frames.is_empty():
		details["stack"] = "\n".join(frames)
	if not structured.is_empty():
		details["frames"] = structured
	sink.call(level, text, details)
