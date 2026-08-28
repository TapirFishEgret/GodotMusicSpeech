@tool
## ============================================================================
## voice_preview_inspector.gd —— Inspector 插件本体
##
## 仅对 VoiceConfig 生效：_parse_end 时在 Inspector 最底部追加预览面板
## ============================================================================
extends EditorInspectorPlugin

const PreviewPanel := preload("preview_panel.gd")


func _can_handle(object: Object) -> bool:
	return object is VoiceConfig


func _parse_begin(object: Object) -> void:
	# 只有 _can_handle 返回 true 的对象才会走到这里
	var panel := PreviewPanel.new()
	panel.config = object
	add_custom_control(panel)
