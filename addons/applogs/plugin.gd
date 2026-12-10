@tool
extends EditorPlugin
## Registers the AppLogs autoload and its Project Settings when the plugin is enabled.

const AUTOLOAD_NAME := "AppLogs"
const AUTOLOAD_PATH := "res://addons/applogs/applogs.gd"

const SETTINGS := [
	{"name": "applogs/api_key", "type": TYPE_STRING, "default": "", "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/endpoint", "type": TYPE_STRING, "default": "", "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/min_level", "type": TYPE_STRING, "default": "info", "hint": PROPERTY_HINT_ENUM, "hint_string": "debug,info,warn,error,fatal"},
	{"name": "applogs/capture_output", "type": TYPE_BOOL, "default": true, "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/enable_in_editor", "type": TYPE_BOOL, "default": false, "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/batch_size", "type": TYPE_INT, "default": 20, "hint": PROPERTY_HINT_RANGE, "hint_string": "1,100,1"},
	{"name": "applogs/flush_interval", "type": TYPE_FLOAT, "default": 5.0, "hint": PROPERTY_HINT_RANGE, "hint_string": "0.5,60,0.5,suffix:s"},
	{"name": "applogs/max_logs_per_second", "type": TYPE_INT, "default": 50, "hint": PROPERTY_HINT_RANGE, "hint_string": "0,1000,1"},
	{"name": "applogs/persist_offline", "type": TYPE_BOOL, "default": true, "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/app_id", "type": TYPE_STRING, "default": "", "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/release", "type": TYPE_STRING, "default": "", "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/build", "type": TYPE_STRING, "default": "", "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/commit", "type": TYPE_STRING, "default": "", "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/breadcrumbs", "type": TYPE_INT, "default": 20, "hint": PROPERTY_HINT_RANGE, "hint_string": "0,100,1"},
	{"name": "applogs/flush_on_error", "type": TYPE_BOOL, "default": false, "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/dedupe_window", "type": TYPE_FLOAT, "default": 10.0, "hint": PROPERTY_HINT_RANGE, "hint_string": "0,300,1,suffix:s"},
	{"name": "applogs/max_logs_per_session", "type": TYPE_INT, "default": 0, "hint": PROPERTY_HINT_RANGE, "hint_string": "0,100000,1"},
	{"name": "applogs/report_previous_crash", "type": TYPE_BOOL, "default": true, "hint": PROPERTY_HINT_NONE, "hint_string": ""},
	{"name": "applogs/capture_web_errors", "type": TYPE_BOOL, "default": true, "hint": PROPERTY_HINT_NONE, "hint_string": ""},
]


func _enable_plugin() -> void:
	_register_settings()
	add_autoload_singleton(AUTOLOAD_NAME, AUTOLOAD_PATH)


func _disable_plugin() -> void:
	remove_autoload_singleton(AUTOLOAD_NAME)


func _enter_tree() -> void:
	_register_settings()


func _register_settings() -> void:
	for s in SETTINGS:
		if not ProjectSettings.has_setting(s.name):
			ProjectSettings.set_setting(s.name, s.default)
		ProjectSettings.set_initial_value(s.name, s.default)
		ProjectSettings.add_property_info({
			"name": s.name,
			"type": s.type,
			"hint": s.hint,
			"hint_string": s.hint_string,
		})
	ProjectSettings.save()
