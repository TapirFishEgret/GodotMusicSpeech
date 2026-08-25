@tool
## ============================================================================
## voice_preview_plugin.gd —— 编辑器中 VoiceConfig 的试听插件入口
## ============================================================================
extends EditorPlugin

const InspectorPluginScript := preload("voice_preview_inspector.gd")

var _inspector_plugin: EditorInspectorPlugin


func _enter_tree() -> void:
	_inspector_plugin = InspectorPluginScript.new()
	add_inspector_plugin(_inspector_plugin)


func _exit_tree() -> void:
	if _inspector_plugin != null:
		remove_inspector_plugin(_inspector_plugin)
		_inspector_plugin = null
