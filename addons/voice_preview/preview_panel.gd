@tool
## ============================================================================
## preview_panel.gd —— Inspector 底部预览面板（含“试听播放”按钮，节点名 _preview）
##
## 职责：
##   1. 把“播放”按钮追加到 VoiceConfig 的 Inspector 最底部；
##   2. 点击按钮 → 取当前配置的 _preview_text → 清一次缓存 → MusicSpeech.speak
##      用当前设置试听一遍。因为每次点击都清缓存，反复改参数同文本也能听到
##      最新效果（缓存键是 “配置实例+文本”，不清就永远命中旧结果）。
##
## 容错：文本为空 / 渲染失败时只 push_warning，
## ============================================================================
extends VBoxContainer

var config: Object


func _init() -> void:
	var sep := HSeparator.new()
	add_child(sep)

	var btn := Button.new()
	btn.name = "_preview"
	btn.text = "▶ 试听播放"
	btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	btn.pressed.connect(_on_preview_pressed)
	add_child(btn)


func _on_preview_pressed() -> void:
	var cfg := config as VoiceConfig
	if cfg == null:
		push_warning("[VoicePreview] 未绑定 VoiceConfig，无法试听。")
		return
	var text := cfg._preview_text.strip_edges()
	if text.is_empty():
		push_warning("[VoicePreview] _preview_text 为空，无内容可试听。")
		return
	
	# 关键：缓存键 = (配置实例, 文本)。同文本改参数后不先清缓存，会命中旧音效。
	MusicSpeech.clear_cache()
	var wav: AudioStreamWAV = MusicSpeech.speak(cfg, text)
	if wav == null:
		push_warning("[VoicePreview] 渲染失败：文本过短或音节数不足。")
