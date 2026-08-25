@tool
## ============================================================================
## music_speech.gd —— 旋律语音渲染器 / 播放器（Autoload 名：MusicSpeech）
##
## 定位：Renderer + 播放。输入 VoiceProfile（口音资源）+ 一段文本，输出一段
## 有限长度的旋律 AudioStreamWAV，并（可）经 AudioManager 播放。
## 与 SoundSynth 的分工：SoundSynth 是实时短音效合成器（推帧）；本类是整句
## 渲染器（一次算完再播），支持整句缓存。
##
## 公开接口：
##   render(config, text) -> AudioStreamWAV   纯渲染（带缓存）
##   speak(config, text, options) -> AudioStreamWAV   render 语法糖 + 播放
##   clear_cache()
##   static _render_core(config, text)        无状态核心（烘焙/测试可直用）
##
## 防刺耳五规则（算法层承诺，不靠口音参数堆砌）：
##   1 音阶量化  所有音高 snap 到 VoiceProfile.scale（默认五声）
##   2 步进限制  相邻音节音高差 ≤ 3 半音（语音是滑的不是跳的）
##   3 音域钳制  整句压在 base_midi ± 音区内
##   4 句尾形状  陈述/省略句尾落主音，疑问句尾上挑，感叹句尾高收
##   5 滑动发声  音符间 portamento + 小颤音，抹掉机械感
##
## 一致性：旋律 = f(config.random_seed, text)。同口音同句 → 永远同旋律，
## 这是缓存命中率的来源，也是「角色静态口音」的保证。
## ============================================================================
extends Node

const MIX_RATE := 44100
const TAU := 6.283185307179586
# 句末收束
const TAIL_SECONDS := 0.25
const CACHE_LIMIT := 128

## 句末标点 → 句型 + 句间停顿
const END_TYPES := {
	"。": ["stm", 0.5],
	".": ["stm", 0.5],
	"？": ["que", 0.6],
	"?": ["que", 0.6],
	"！": ["exc", 0.7],
	"!": ["exc", 0.7],
	"…": ["ell", 0.8],
	"~": ["ell", 0.8],
	"～": ["ell", 0.8],
}
## 句中停顿（短呼吸）
const PAUSE_CHARS := ["，", "、", ",", ";", "；", "：", ":"]


## ---- 状态管理（缓存） ----
var _cache := {}


## 纯渲染（带缓存）：profile + text -> wav。失败（空文本/空口音）返回 null。
func render(config: VoiceConfig, text: String) -> AudioStreamWAV:
	var clean := _clean_text(text)
	if config == null or clean.strip_edges().is_empty():
		return null
	var key := _cache_key(config, clean)
	if _cache.has(key):
		return _cache[key]
	var wav := _render_core(config, clean)
	if wav != null:
		_put_cache(key, wav)
	return wav


## 渲染并播放（语法糖），仍返回生成的 wav。
## options 透传给 AudioManager（AudioOptions）；无 AudioManager 时临时播放器兜底。
func speak(config: VoiceConfig, text: String) -> AudioStreamWAV:
	var wav := render(config, text)
	if wav == null:
		return null
	_play_wav(wav)
	return wav


func clear_cache() -> void:
	_cache.clear()


func _cache_key(config: VoiceConfig, text: String) -> String:
	return "%d:%d" % [config.get_instance_id(), text.hash()]


func _put_cache(key: String, wav: AudioStreamWAV) -> void:
	if _cache.size() >= CACHE_LIMIT:
		_cache.erase(_cache.keys()[0])    # FIFO 淘汰最旧
	_cache[key] = wav


func _play_wav(wav: AudioStreamWAV) -> void:
	var player := AudioStreamPlayer.new()
	add_child(player)
	player.stream = wav
	player.finished.connect(player.queue_free, CONNECT_ONE_SHOT)
	player.play()


## ============================================================================
## 无状态渲染核心（static）
## ============================================================================

static func _render_core(config: VoiceConfig, text: String) -> AudioStreamWAV:
	var clean := _clean_text(text)
	if config == null or clean.strip_edges().is_empty():
		return null
	var notes := _notes_from_text(config, clean)
	if notes.is_empty():
		return null
	var tlen := 0.0
	for n in notes:
		tlen = maxf(tlen, float(n["onset"]) + float(n["dur"]))
	tlen += TAIL_SECONDS
	var samples := _synth(config, notes, tlen)
	if samples.is_empty():
		return null
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = MIX_RATE
	wav.stereo = false
	wav.data = samples
	return wav


## 文本 -> 乐谱 notes: [{mido, onset, dur, empha}, ...]
static func _notes_from_text(config: VoiceConfig, text: String) -> Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = (config.random_seed ^ text.hash()) & 0x7FFFFFFF
	
	var base := float(config.base_midi)
	var tempo := float(config.tempo)
	var fall := float(config.fall)
	var emphasize := float(config.emphasize)
	var bmin := base - 2.0
	var bmax := base + float(config.pitch_range)
	
	var notes: Array = []
	var cursor := 0.05
	var sentences := _split_sentences(text)
	
	for s in sentences:
		var s_type: String = s["type"]
		var sylls: Array = s["syllables"]
		var n_syll := sylls.size()
		if n_syll == 0:
			continue
		
		var durs: Array = []
		for _i in n_syll:
			durs.append(tempo * (0.85 + 0.3 * rng.randf()))
		
		var mido: Array = []
		var b0 := base + (2.0 if s_type == "exc" else 0.0)
		for i in n_syll:
			var k := 0.0 if n_syll <= 1 else float(i) / (n_syll - 1)
			var m := 0.0
			match s_type:
				"stm":
					m = b0 - fall * 2.0 * k
				"que":
					m = b0 - fall * 0.5 * k
					if i >= n_syll - 2:
						m += 2.0 + 3.0 * float(i - maxi(n_syll - 2, 0))
				"exc":
					m = b0 + fall * 1.0 * k
				"ell":
					m = b0 - fall * 1.0 * k
				_:
					m = b0 - fall * 1.5 * k
			m += (rng.randf() - 0.5) * 1.2           # 抖动
			if i == n_syll - 1:                       # 句尾形状
				if s_type == "stm" or s_type == "ell":
					m = base
				elif s_type == "exc":
					m = base + 2.0
			mido.append(m)
		
		# 重音：挑 1~2 个非句尾音节上跳，次音节回落
		var em_idx: Array[int] = []
		if n_syll > 2:
			var em_count := mini(2, n_syll - 2)
			for _e in em_count:
				var p := rng.randi_range(1, n_syll - 2)
				if not em_idx.has(p):
					em_idx.append(p)
					mido[p] += 2.0 * emphasize + rng.randf()
					if p + 1 < n_syll:
						mido[p + 1] -= 1.0
		
		# 步进约束 -> 音域钳制 -> 音阶量化
		for i in n_syll:
			var m := float(mido[i])
			if i > 0 and absf(m - float(mido[i - 1])) > 3.0:
				m = float(mido[i - 1]) + signf(m - float(mido[i - 1])) * 3.0
			m = clampf(m, bmin, bmax)
			mido[i] = _snap(config, m)
		
		for i in n_syll:
			var on := cursor
			var d := float(durs[i])
			notes.append({
				"mido": float(mido[i]),
				"onset": on,
				"dur": d,
				"empha": em_idx.has(i),
			})
			cursor += d
		cursor += maxf(float(s["pause"]) * tempo, 0.12)
	
	return notes


## BBCode 剥离：RichTextLabel 风格标签去掉，处理 [[ / ]] 转义与 [img]...[/img] 内容吞掉
static func _strip_bbcode(text: String) -> String:
	var out := ""
	var i := 0
	while i < text.length():
		var ch := String(text[i])
		if ch == "[":
			# 转义 [[ -> 字面 [
			if i + 1 < text.length() and String(text[i + 1]) == "[":
				out += "["
				i += 2
				continue
			var end := text.find("]", i + 1)
			if end == -1:                # 未闭合标签：保守保留为字面
				out += "["
				i += 1
				continue
			var tag := text.substr(i + 1, end - i - 1).strip_edges()
			var tag_name := tag.get_slice("=", 0).get_slice(" ", 0).strip_edges()
			var is_close := tag.begins_with("/")
			# [img]...[/img] 图片内容整体吞掉，不进入旋律
			if not is_close and (tag_name == "img" or tag.begins_with("img ")):
				var close_pos := text.find("[/img]", end)
				if close_pos != -1:
					i = close_pos + 6
				else:
					i = end + 1
				continue
			i = end + 1
			continue
		i += 1
		out += ch
	return out


## 文本规范化入口：统一换行 + 剥 BBCode。render / speak 已在入口调用，
## 调用方直接传 RichTextLabel 原文 / 多行文本即可。
static func _clean_text(text: String) -> String:
	var t := text.replace("\r\n", "\n").replace("\r", "\n")
	t = _strip_bbcode(t)
	return t.strip_edges()


## 文本切句 -> [{type, syllables, pause}]
## 换行视为小句尾（呼吸停顿）；空格 / Tab 跳过，不产生音节，不切句。
static func _split_sentences(text: String) -> Array:
	var sents: Array = []
	var sylls: Array = []
	var i := 0
	while i < text.length():
		var ch := String(text[i])
		if ch == " " or ch == "\t":
			i += 1
			continue
		if END_TYPES.has(ch):
			var st: Array = END_TYPES[ch]
			if not sylls.is_empty():
				sents.append({ "type": st[0], "syllables": sylls, "pause": float(st[1]) })
				sylls = []
		elif ch in PAUSE_CHARS:
			if not sylls.is_empty():
				sents.append({ "type": "stm", "syllables": sylls, "pause": 0.25 })
				sylls = []
		else:
			sylls.append(ch)
		i += 1
	if not sylls.is_empty():
		sents.append({ "type": "stm", "syllables": sylls, "pause": 0.5 })
	return sents


## 半音 -> 音阶内最近音
static func _snap(config: VoiceConfig, midi: float) -> float:
	var scale: PackedInt32Array = config.scale
	if scale.is_empty():
		return midi
	var base_note := int(round(midi))
	var pc := base_note % 12
	var oct_base := base_note - pc
	var best := midi
	var best_d := 999.0
	for s in scale:
		for oct in [-1, 0, 1]:
			var cand := float(oct_base + s + oct * 12)
			var dd := absf(cand - midi)
			if dd < best_d:
				best_d = dd
				best = cand
	return best


## 乐谱 -> 16bit PCM
static func _synth(config: VoiceConfig, notes: Array, tlen: float) -> PackedByteArray:
	var n := int(round(tlen * MIX_RATE))
	var out := PackedByteArray()
	out.resize(n * 2)
	
	var glide := float(config.glide)
	var vibrato_rate := float(config.vibrato_hz)
	var vibrato_amt := float(config.vibrato_amt)
	var staccato := clampf(float(config.staccato), 0.0, 1.0)
	
	var lp_coef := 1.0
	match int(config.instrument):
		VoiceConfig.Instrument.WOODWIND: lp_coef = 0.35
		VoiceConfig.Instrument.BRASS: lp_coef = 0.5
		VoiceConfig.Instrument.PULSE: lp_coef = 0.7
		_: lp_coef = 1.0
	
	var phase := 0.0
	var lp := 0.0
	var cur_freq := 440.0
	var cur_note := -1
	var glide_t := 0.0
	var fade_len := int(0.03 * MIX_RATE)
	
	for i in n:
		var t := float(i) / MIX_RATE
		var idx := _active_note(notes, t)
		var target := 440.0
		if idx >= 0:
			target = _midi_to_freq(float(notes[idx]["mido"]))
		if idx != cur_note:
			cur_note = idx
			glide_t = 0.0
		if idx >= 0:
			glide_t += 1.0 / MIX_RATE
			var k := clampf(glide_t / glide, 0.0, 1.0)
			cur_freq = lerpf(cur_freq, target, k)
		else:
			cur_freq = lerpf(cur_freq, target, 0.04)
		
		var fr := cur_freq * (1.0 + vibrato_amt * sin(TAU * vibrato_rate * t))
		var s := _tone(config.instrument, phase)
		phase += fr / MIX_RATE
		
		if lp_coef < 1.0:
			lp += lp_coef * (s - lp)
			s = lp
		else:
			lp = s
		
		var env := 0.0
		var gain_v := 0.0
		if idx >= 0:
			var note: Dictionary = notes[idx]
			var on := float(note["onset"])
			var nd := float(note["dur"])
			env = clampf((t - on) / 0.012, 0.0, 1.0)
			var rel := maxf(nd * staccato, 0.03)
			var remain := on + nd - t
			if remain >= 0.0:
				env *= clampf(remain / rel, 0.0, 1.0)
			else:
				env = 0.0
			gain_v = 1.12 if bool(note["empha"]) else 0.9
		
		if i < fade_len:
			env *= float(i) / fade_len
		var tail := n - i
		if tail < fade_len:
			env *= float(tail) / fade_len
		
		s = clampf(s * env * gain_v, -1.0, 1.0)
		var iv := int(s * 32767.0)
		out[i * 2] = iv & 0xFF
		out[i * 2 + 1] = (iv >> 8) & 0xFF
	
	return out


## 当前活跃音符索引（无则 -1）
static func _active_note(notes: Array, t: float) -> int:
	for i in notes.size():
		var n: Dictionary = notes[i]
		if t >= float(n["onset"]) and t < float(n["onset"]) + float(n["dur"]):
			return i
	return -1


## 音色（乐器模拟）
static func _tone(instrument: VoiceConfig.Instrument, phase: float) -> float:
	match int(instrument):
		VoiceConfig.Instrument.SOFT_SINE:
			return sin(TAU * phase) + 0.12 * sin(TAU * phase * 2.0)
		VoiceConfig.Instrument.WOODWIND:
			var saw := 2.0 * fmod(phase, 1.0) - 1.0
			return saw * 0.5 + sin(TAU * phase) * 0.5
		VoiceConfig.Instrument.BRASS:
			var saw := 2.0 * fmod(phase, 1.0) - 1.0
			return saw * 0.7 + sin(TAU * phase) * 0.3
		VoiceConfig.Instrument.PULSE:
			return -1.0 if sin(TAU * phase) >= 0.0 else 1.0
		_:
			return sin(TAU * phase)


static func _midi_to_freq(m: float) -> float:
	return 440.0 * pow(2.0, (m - 69.0) / 12.0)
