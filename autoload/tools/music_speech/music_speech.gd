@tool
## ============================================================================
## music_speech.gd —— 旋律语音渲染器 / 播放器（Autoload 名：MusicSpeech）
##
## 定位：Renderer + 播放。输入 VoiceConfig（口音资源）+ 一段文本，输出一段
## 有限长度的旋律 AudioStreamWAV，并直接播放（临时 AudioStreamPlayer 兜底）。
## 本类是"整句渲染器"（一次算完再播），不是实时短音效合成器，因此可做整句缓存。
##
## 公开接口：
##   render(config, text) -> AudioStreamWAV   纯渲染（带缓存）
##   speak(config, text) -> AudioStreamWAV     render 语法糖 + 播放
##   clear_cache()
##   static _render_core(config, text)         无状态核心（烘焙/测试可直用）
##
## 双渲染模式（VoiceConfig.render_mode）：
##   SPEECH —— 逐音节"唱出文字"（原版行为；防刺耳五规则对本模式成立）：
##       1 音阶量化  所有音高 snap 到 VoiceConfig.scale（默认五声）
##       2 步进限制  相邻音节音高差 ≤ 3 半音（语音是滑的不是跳的）
##       3 音域钳制  整句压在 base_midi ± 音区内
##       4 句尾形状  陈述/省略句尾落主音，疑问句尾上挑，感叹句尾高收
##       5 滑动发声  音符间 portamento + 小颤音，抹掉机械感
##   MELODY —— V3 旋律引擎（放弃逐音节作曲）：
##       唯一保留的是"语调"：句号/换行(等价) 落主音、叹号高收、问号上挑、
##       省略号=淡出缓落（末音拉长）。换行句的呼吸更短（小换气层级）。
##       整段旋律恒在 0.5 ~ melody_duration 秒内：分句少则片段宽舒，
##       分句多则片段压缩——超长文本也只是一小段（饥荒式）。
##       悦耳性由五声音阶动机模板（MELODY_TEMPLATES）保证；
##       文本长度不决定旋律长度，只作为 Seed 的一部分（text.hash()），
##       Seed 决定"选哪条模板 / 整段移调 / 节奏抖动"。同文本同 seed → 永远同旋律。
##
## 多语言文本解析（表音文字支持）：
##   汉字 / 假名 / 谚文 → 一字符一乐音单位；
##   拉丁字母（拉丁 / 希腊 / 西里尔字母）→ 按词聚合，词内按「元音簇」拆音节；
##   句点后跟字母 / 数字视为缩写 / 小数（e.g. / 3.14）不切句。详见 _split_sentences。
##
## 一致性：旋律 = f(config.random_seed ^ text.hash(), ...)。
## 同口音同句 → 永远同旋律，这是缓存命中率的来源，也是「角色静态口音」的保证。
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
## MELODY 动机模板（五声音阶"度数索引"，0 = 主音）。
## 悦耳性由这些骨架保证——Seed 只决定"选哪条 / 移调 / 节奏抖"，不决定好不好听。
## 全部起于 0（主音）并落回 0，末端 1~2 音会被"语调终止式"覆盖（见 _melody_from_sentences）。
const MELODY_TEMPLATES := [
	[0, 1, 2, 3, 2, 0],       # 上探回落（级进上行后收）
	[0, 1, 3, 4, 3, 1, 0],    # 拱形（低起高弧回落）
	[0, 2, 1, 3, 2, 1, 0],    # 波浪游（小起伏推进）
	[3, 2, 1, 0],             # 下行收束（从高缓落）
	[0, 3, 1, 3, 0],          # 四度跳进（明确跳两回）
	[0, 1, 0, 2, 1, 0],       # 级进回流（窄幅逗留）
	[0, 2, 3, 4, 2, 0],       # 高峰探顶（上探最高再落）
	[0, 3, 4, 3, 0],          # 高音轻铃（铃铛式高亮）
]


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
## 播放使用临时 AudioStreamPlayer，播完自动释放，无外部音频总线依赖。
func speak(config: VoiceConfig, text: String) -> AudioStreamWAV:
	var wav := render(config, text)
	if wav == null:
		return null
	_play_wav(wav)
	return wav


func clear_cache() -> void:
	_cache.clear()


func _cache_key(config: VoiceConfig, text: String) -> String:
	return "%d:%d:%d" % [config.get_instance_id(), text.hash(), int(config.render_mode)]


func _put_cache(key: String, wav: AudioStreamWAV) -> void:
	if _cache.size() >= CACHE_LIMIT:
		_cache.erase(_cache.keys()[0])
	_cache[key] = wav


func _play_wav(wav: AudioStreamWAV) -> void:
	var player := AudioStreamPlayer.new()
	add_child(player)
	player.stream = wav
	player.finished.connect(player.queue_free, CONNECT_ONE_SHOT)
	player.play()


## 无状态渲染
static func _render_core(config: VoiceConfig, text: String) -> AudioStreamWAV:
	var clean := _clean_text(text)
	if config == null or clean.strip_edges().is_empty():
		return null
	var notes: Array = []
	if int(config.render_mode) == int(VoiceConfig.RenderMode.MELODY):
		var sents := _split_sentences(clean, int(config.text_mode))
		notes = _melody_from_sentences(config, clean, sents)
	else:
		notes = _notes_from_text(config, clean)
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


## ============================================================================
## SPEECH 模式
## ============================================================================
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
	var sentences := _split_sentences(text, int(config.text_mode))
	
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


## ============================================================================
## 旋律模式乐谱生成：文本 -> notes: [{mido, onset, dur, empha}, ...]
## ============================================================================
## 旋律模式乐谱生成：
##   - 句号 / 换行（等价）→ 片段末音落主音（陈述收）
##   - 叹号 → 末音高收（主音上方，力度重）
##   - 问号 → 末两音 主音→高音 上挑
##   - 省略号 → 缓落主音 + 末音拉长（淡出拖尾）
## 整段恒在 0.5 ~ melody_duration 秒内：
##   total = clamp(分句数 × 0.45, 0.5, melody_duration)；
##   分句多则每个片段压缩（长段也只一小段）。
## 悦耳性由 MELODY_TEMPLATES 保证；Seed → 选模板 / 整段移调 / 节奏抖动。
static func _melody_from_sentences(config: VoiceConfig, text: String, sentences: Array) -> Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = (config.random_seed ^ text.hash() ^ 0x51ED2701) & 0x7FFFFFFF
	
	var base := float(config.base_midi)
	var bmin := base - 3.0
	var bmax := base + float(config.pitch_range)
	var scale: PackedInt32Array = config.scale
	var n_deg := scale.size()
	if n_deg == 0:
		return []
	
	var target_dur := clampf(float(config.melody_duration), 0.5, 2.0)
	var variation := clampf(float(config.melody_variation), 0.0, 1.0)
	
	# 只收集"有几个分句 + 每句什么语调"，字数不再参与。
	# 停顿 >= 0.4 是正句（句号/问/叹/省略），否则是换行/逗号产生的小句。
	var parts: Array = []
	for s in sentences:
		var sylls: Array = s["syllables"]
		if sylls.is_empty():
			continue
		parts.append({
			"type": s["type"],
			"big": float(s["pause"]) >= 0.4,
		})
	var n_parts := parts.size()
	if n_parts == 0:
		return []
	
	# 总时长：分句数 × 0.45 基准，钳在 0.5 ~ target_dur（长段封顶 = 一小段）
	var total := clampf(float(n_parts) * 0.45, 0.5, target_dur)
	var per := total / float(n_parts)
	
	var notes: Array = []
	var cursor := 0.05
	for part in parts:
		var s_type: String = part["type"]
		var big: bool = part["big"]
		# 呼吸：正句 90ms，小句（换行/逗号）50ms
		var breath := 0.09 if big else 0.05
		var avail := maxf(per - breath, 0.12)
		
		# 模板骨架：Seed 抽动机 + 整段移调（变奏度高才移调；移调是整段一致，不破坏骨架）
		var tmpl: Array = MELODY_TEMPLATES[rng.randi_range(0, MELODY_TEMPLATES.size() - 1)]
		var offset := rng.randi_range(-1, 1) if variation >= 0.35 else 0
		var templ: Array = []
		for v in tmpl:
			templ.append(clampi(int(v) + offset, 0, n_deg - 1))
		var tl := templ.size()
		
		# 语调终止式：句尾 1~2 音由句型决定（唯一保留的"标点 -> 声调"）
		match s_type:
			"stm":
				if tl >= 2:
					templ[tl - 2] = clampi(templ[tl - 2] - 1, 0, n_deg - 1)
				templ[tl - 1] = 0
			"que":
				if tl >= 2:
					templ[tl - 2] = 0
				templ[tl - 1] = maxi(n_deg - 1, 0)
			"exc":
				if tl >= 2:
					templ[tl - 2] = clampi(templ[tl - 2] + 1, 0, n_deg - 1)
				templ[tl - 1] = maxi(n_deg - 1, 0)
			"ell":
				if tl >= 2:
					templ[tl - 2] = clampi(templ[tl - 2] - 1, 0, n_deg - 1)
				templ[tl - 1] = 0
		
		# 语调节奏：前段共享 head_frac 时长，末音占余量（ell 最慢 = 淡出拖尾，que 略慢 = 悬停）
		var head_frac := 0.62
		match s_type:
			"ell": head_frac = 0.48
			"que": head_frac = 0.55
			"exc": head_frac = 0.58
		var head_total := avail * head_frac
		var head_each := head_total / float(maxi(tl - 1, 1))
		
		for h in tl:
			var on := cursor
			var d := 0.0
			if h == tl - 1:
				d = avail - head_total          # 末音（含语调的拖尾/悬停余量）
			else:
				d = head_each * (1.0 + (rng.randf() - 0.5) * 0.16 * variation)
			var mi := base + float(scale[templ[h]]) + (rng.randf() - 0.5) * 0.4
			if mi > bmax:
				mi = bmax - 0.3
			elif mi < bmin:
				mi = bmin + 0.3
			mi = _snap(config, mi)
			notes.append({
				"mido": mi,
				"onset": on,
				"dur": d,
				"empha": h == 0,
			})
			cursor += d
		cursor += breath
	
	return notes


## ============================================================================
## 公共解析层
## ============================================================================
## 文本规范化入口：统一换行 + 剥 BBCode。render / speak 已在入口调用，
## 调用方直接传 RichTextLabel 原文 / 多行文本即可。
static func _clean_text(text: String) -> String:
	var t := text.replace("\r\n", "\n").replace("\r", "\n")
	t = _strip_bbcode(t)
	return t.strip_edges()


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


## 文本切句 -> [{type, syllables, pause}]
## 换行视为小句尾（呼吸停顿）；空格 / Tab 跳过，不切句。
##
## 分词规则（多语言，mode 见 VoiceConfig.TextMode）：
##   汉字 / 假名 / 谚文   → 一个字符 = 一个乐音单位；
##   拉丁字母（拉丁 / 希腊 / 西里尔）→ 按"词"聚合，词内按元音簇拆音节（表音文字）；
##   撇号（' / ’）并入单词内部；连字符 / 下划线切词但不切句；
##   句点 "." 后跟字母/数字/句点 → 缩写（e.g.）/ 小数（3.14）/ 省略号（...），跳过不切句；
##   数字与其他符号 → 跳过，不产生音节。
static func _split_sentences(text: String, mode: int = VoiceConfig.TextMode.AUTO) -> Array:
	var sents: Array = []
	var sylls: Array = []
	var word := ""               # 拉丁词缓冲
	var i := 0
	var n := text.length()
	while i < n:
		var ch := String(text[i])
		if ch == " " or ch == "\t":
			_flush_word(sylls, word, mode)
			word = ""
			i += 1
		elif ch == "\n":
			# 换行 = 小句尾呼吸，切句但不带句型
			_flush_word(sylls, word, mode)
			word = ""
			if not sylls.is_empty():
				sents.append({ "type": "stm", "syllables": sylls, "pause": 0.25 })
				sylls = []
			i += 1
		elif _is_cjk(ch):
			_flush_word(sylls, word, mode)
			word = ""
			sylls.append(ch)
			i += 1
		elif _is_latin_letter(ch):
			word += ch
			i += 1
		elif ch == "'" or ch == "’":
			# 撇号属于单词内部（don't / l'appartement）
			if not word.is_empty():
				word += ch
			i += 1
		elif ch in ["-", "‐", "‑", "–", "—", "_"]:
			# 连字符 / 下划线：在词内切词，不切句
			_flush_word(sylls, word, mode)
			word = ""
			i += 1
		elif ch == ".":
			# 句点：后跟字母 / 数字 / 句点 → 缩写、小数、"..."，跳过；
			# 其余（后跟空格 / 换行 / 结尾 / 汉字等）→ 句末陈述
			var nx := text[i + 1] if i + 1 < n else ""
			if nx == "" or _is_latin_letter(nx) or _is_digit(nx) or nx == ".":
				i += 1
			else:
				_flush_word(sylls, word, mode)
				word = ""
				if not sylls.is_empty():
					sents.append({ "type": "stm", "syllables": sylls, "pause": 0.5 })
					sylls = []
				i += 1
		elif END_TYPES.has(ch):
			var st: Array = END_TYPES[ch]
			_flush_word(sylls, word, mode)
			word = ""
			if not sylls.is_empty():
				sents.append({ "type": st[0], "syllables": sylls, "pause": float(st[1]) })
				sylls = []
			i += 1
		elif PAUSE_CHARS.has(ch):
			_flush_word(sylls, word, mode)
			word = ""
			if not sylls.is_empty():
				sents.append({ "type": "stm", "syllables": sylls, "pause": 0.25 })
				sylls = []
			i += 1
		else:
			# 数字、其他符号：跳过，不产生音节
			i += 1
	_flush_word(sylls, word, mode)
	if not sylls.is_empty():
		sents.append({ "type": "stm", "syllables": sylls, "pause": 0.5 })
	return sents


## 「把累积的拉丁词按当前模式并入音节列表」
## CJK 模式：每个字母一个单位（兼容旧行为）；否则按元音簇拆成 n 个音节。
static func _flush_word(sylls: Array, word: String, mode: int) -> void:
	if word.is_empty():
		return
	if mode == VoiceConfig.TextMode.CJK:
		for i in word.length():
			sylls.append(String(word[i]))
	else:
		var count := _latin_syllable_count(word)
		for _k in count:
			sylls.append("·")


## 拉丁词 -> 音节数：数"元音簇"，规则见各辅助函数。
## 例：hello→2，voice→1，computer→3，beautiful→3，name→1。
static func _latin_syllable_count(word: String) -> int:
	var p_len := word.length()
	if p_len == 0:
		return 1
	var count := 0
	var in_vowel := false
	for i in p_len:
		var v := _is_vowel(word, i)
		if v and not in_vowel:
			count += 1
		in_vowel = v
	# 静默 e：词尾的单个 e 且前接辅音通常不发音（voice / name / like）
	var last := word[p_len - 1]
	if last == "e" or last == "E":
		if p_len < 2 or not _is_basic_vowel(word[p_len - 2]):
			count = maxi(count - 1, 0)
	return clampi(maxi(count, 1), 1, 6)


## 拉丁串中位置 i 的字符是否是元音（y 按上下文判断）
static func _is_vowel(w: String, i: int) -> bool:
	var ch := w[i]
	if _is_basic_vowel(ch):
		return true
	if ch.to_lower() != "y":
		return false
	# y：后接元音 → 辅音（yellow / year）；其余情况（词尾、前后辅音）→ 元音（my / happy / say）
	if i + 1 < w.length():
		if _is_basic_vowel(w[i + 1]):
			return false
	return true


## 基本元音：a/e/i/o/u + 常见带音符元音（é è ê ï ö ü ã å æ ø 等小写形态）
static func _is_basic_vowel(ch: String) -> bool:
	var c := ch.to_lower()
	if c in ["a", "e", "i", "o", "u"]:
		return true
	if c.is_empty():
		return false
	var cp := c.unicode_at(0)
	return cp in [
		0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE8, 0xE9, 0xEA, 0xEB,
		0xEC, 0xED, 0xEE, 0xEF, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF8, 0xF9,
		0xFA, 0xFB, 0xFC, 0xFD, 0xFF,
		0x101, 0x103, 0x105, 0x113, 0x116, 0x11B, 0x12B, 0x12F, 0x139, 0x14D, 0x16B,
	]


## 汉字 / 日文假名 / 谚文（一字符一音的表意 / 音节文字）
static func _is_cjk(ch: String) -> bool:
	var cp := ch.unicode_at(0)
	if cp >= 0x3040 and cp <= 0x30FF: return true    # 假名
	if cp >= 0x31F0 and cp <= 0x31FF: return true    # 片假名扩充
	if cp >= 0x3400 and cp <= 0x4DBF: return true    # CJK 扩展 A
	if cp >= 0x4E00 and cp <= 0x9FFF: return true    # CJK 统一表意
	if cp >= 0xAC00 and cp <= 0xD7A3: return true    # 谚文音节
	if cp >= 0xF900 and cp <= 0xFAFF: return true    # CJK 兼容表意
	return cp >= 0x20000 and cp <= 0x2FA1F           # CJK 扩展 B+


## 拉丁字母（含带音符拉丁、希腊、西里尔）
static func _is_latin_letter(ch: String) -> bool:
	if ch == "×" or ch == "÷":
		return false         # 排除乘除号（同在拉丁-1 区间）
	var cp := ch.unicode_at(0)
	if cp >= 0x41 and cp <= 0x5A: return true    # A–Z
	if cp >= 0x61 and cp <= 0x7A: return true    # a–z
	if cp >= 0xC0 and cp <= 0x24F: return true   # 拉丁-1 补充 + 拉丁扩展 A/B
	if cp >= 0x370 and cp <= 0x3FF: return true  # 希腊字母
	if cp >= 0x400 and cp <= 0x4FF: return true  # 西里尔字母
	return false


## 阿拉伯数字（含全角数字）——仅用于句点缩写判定，本身不产生音符
static func _is_digit(ch: String) -> bool:
	var cp := ch.unicode_at(0)
	return (cp >= 0x30 and cp <= 0x39) or (cp >= 0xFF10 and cp <= 0xFF19)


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


## ============================================================================
## 合成引擎：乐谱 -> 16bit PCM（每乐器独立质感参数组）
## ============================================================================
## 乐谱 -> 16bit PCM
static func _synth(config: VoiceConfig, notes: Array, tlen: float) -> PackedByteArray:
	var n := int(round(tlen * MIX_RATE))
	var out := PackedByteArray()
	out.resize(n * 2)
	
	var vibrato_rate := float(config.vibrato_hz)
	var vibrato_amt := float(config.vibrato_amt)
	
	# 每乐器独立音色参数：attack（起音）/ rel_mul（释音倍率）/ decay（中段衰减）
	# / noise（气声）/ detune（失谐）/ det_mix（失谐混合）/ lp（低通）
	var p := _instrument_params(int(config.instrument))
	var attack := float(p["attack"])
	var rel_mul := float(p["rel_mul"])
	var decay := float(p["decay"])
	var noise_amt := float(p["noise"])
	var detune_semi := float(p["detune"])
	var det_mix := float(p["det_mix"])
	var lp_coef := float(p["lp"])
	
	# MELODY：音符之间靠休止分开，长滑音会糊掉旋律（收短）；
	# 断奏也不应压缩旋律音符（staccato 只作用于 SPEECH 的音节颗粒）。
	var glide := float(config.glide)
	var staccato := clampf(float(config.staccato), 0.0, 1.0)
	if int(config.render_mode) == int(VoiceConfig.RenderMode.MELODY):
		glide = minf(glide, 0.02)
		staccato = 1.0
		
	var phase := 0.0
	var phase2 := 0.0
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
		# 主振荡器 + 失谐第二振荡器（群感 / 泛音漂浮）+ 气声噪声
		var s := _tone(config.instrument, phase)
		var fr2 := fr * pow(2.0, detune_semi / 12.0)
		if det_mix > 0.0:
			var s_det := _tone(config.instrument, phase2)
			s = lerpf(s, s_det, det_mix)
		phase2 += fr2 / MIX_RATE
		if noise_amt > 0.0:
			s += _hash_noise(t * 1450.0) * noise_amt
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
			env = clampf((t - on) / attack, 0.0, 1.0)
			var rel := maxf(nd * rel_mul * staccato, 0.03)
			var remain := on + nd - t
			if remain >= 0.0:
				env *= clampf(remain / rel, 0.0, 1.0)
				if decay > 0.0:
					env *= exp(-decay * maxf(t - on - attack * 0.5, 0.0))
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


static func _midi_to_freq(m: float) -> float:
	return 440.0 * pow(2.0, (m - 69.0) / 12.0)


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
		VoiceConfig.Instrument.PULSE25:
			return 1.0 if fmod(phase, 1.0) < 0.25 else -1.0
		VoiceConfig.Instrument.SAW:
			return 2.0 * fmod(phase, 1.0) - 1.0
		VoiceConfig.Instrument.ORGAN:
			var saw := 2.0 * fmod(phase, 1.0) - 1.0
			return sin(TAU * phase) * 0.5 + sin(TAU * phase * 2.0) * 0.35 + saw * 0.15
		VoiceConfig.Instrument.FLUTE:
			return sin(TAU * phase) * 0.85 + sin(TAU * phase * 2.0) * 0.05 + sin(TAU * phase * 3.0) * 0.1
		VoiceConfig.Instrument.STRINGS:
			var saw := 2.0 * fmod(phase, 1.0) - 1.0
			return saw * 0.55 + sin(TAU * phase) * 0.45
		VoiceConfig.Instrument.OBOE:
			var saw := 2.0 * fmod(phase, 1.0) - 1.0
			return saw * 0.55 + sin(TAU * phase) * 0.4 + sin(TAU * phase * 2.0) * 0.3
		VoiceConfig.Instrument.BELL:
			return sin(TAU * phase) * 0.6 + sin(TAU * phase * 3.0) * 0.3 + sin(TAU * phase * 5.0) * 0.15
		VoiceConfig.Instrument.BASS_SAW:
			var saw := 2.0 * fmod(phase, 1.0) - 1.0
			return saw * 0.85 + sin(TAU * phase) * 0.15
		_:
			return sin(TAU * phase)


## 每乐器音色参数表：
## attack（起音秒）· rel_mul（释音倍率）· decay（中段指数衰减 1/s，0=无）
## noise（气声噪声幅度）· detune（失谐半音）· det_mix（失谐混合比例 0~1）· lp（低通系数）
##
## 原版所有乐器共享同一包络 + 单一低通，「听感差异 = 亮度不同」；
## 参数化后各乐器起弓 / 吹气 / 衰减特性不同，乐器本身可分辨——波形层承诺，不靠额外参数堆砌。
static func _instrument_params(instrument: int) -> Dictionary:
	match instrument:
		VoiceConfig.Instrument.SOFT_SINE:
			return {"attack": 0.012, "rel_mul": 1.0, "decay": 0.0, "noise": 0.0, "detune": 0.0, "det_mix": 0.0, "lp": 1.0}
		VoiceConfig.Instrument.WOODWIND:
			return {"attack": 0.03, "rel_mul": 0.45, "decay": 1.2, "noise": 0.05, "detune": 0.02, "det_mix": 0.3, "lp": 0.35}
		VoiceConfig.Instrument.BRASS:
			return {"attack": 0.08, "rel_mul": 0.6, "decay": 0.8, "noise": 0.02, "detune": 0.03, "det_mix": 0.35, "lp": 0.5}
		VoiceConfig.Instrument.PULSE:
			return {"attack": 0.004, "rel_mul": 0.5, "decay": 0.0, "noise": 0.0, "detune": 0.0, "det_mix": 0.0, "lp": 0.7}
		VoiceConfig.Instrument.PULSE25:
			return {"attack": 0.004, "rel_mul": 0.5, "decay": 0.0, "noise": 0.0, "detune": 0.0, "det_mix": 0.0, "lp": 0.75}
		VoiceConfig.Instrument.SAW:
			return {"attack": 0.006, "rel_mul": 0.5, "decay": 0.0, "noise": 0.0, "detune": 0.02, "det_mix": 0.25, "lp": 0.55}
		VoiceConfig.Instrument.ORGAN:
			return {"attack": 0.018, "rel_mul": 0.9, "decay": 0.0, "noise": 0.0, "detune": 0.012, "det_mix": 0.2, "lp": 0.85}
		VoiceConfig.Instrument.FLUTE:
			return {"attack": 0.02, "rel_mul": 0.45, "decay": 1.5, "noise": 0.08, "detune": 0.015, "det_mix": 0.3, "lp": 1.0}
		VoiceConfig.Instrument.STRINGS:
			return {"attack": 0.12, "rel_mul": 0.8, "decay": 0.6, "noise": 0.02, "detune": 0.05, "det_mix": 0.5, "lp": 0.45}
		VoiceConfig.Instrument.OBOE:
			return {"attack": 0.06, "rel_mul": 0.5, "decay": 1.0, "noise": 0.015, "detune": 0.02, "det_mix": 0.3, "lp": 0.6}
		VoiceConfig.Instrument.BELL:
			return {"attack": 0.002, "rel_mul": 1.2, "decay": 3.5, "noise": 0.0, "detune": 0.04, "det_mix": 0.3, "lp": 0.9}
		VoiceConfig.Instrument.BASS_SAW:
			return {"attack": 0.02, "rel_mul": 0.6, "decay": 0.0, "noise": 0.01, "detune": 0.03, "det_mix": 0.35, "lp": 0.3}
		_:
			return {"attack": 0.012, "rel_mul": 1.0, "decay": 0.0, "noise": 0.0, "detune": 0.0, "det_mix": 0.0, "lp": 1.0}


## 确定性伪噪声（气声）：只依赖 t，保证同文本同旋律（缓存仍可命中）
static func _hash_noise(t: float) -> float:
	var x := sin(t * 127.1 + 311.7) * 43758.5453
	return fmod(x, 1.0) * 2.0 - 1.0
