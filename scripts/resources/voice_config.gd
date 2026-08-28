@tool
## ============================================================================
## VoiceConfig.gd —— 口音配置资源
##
## 每个角色一张表，合成时完全由本资源描述
## "嗓音"，不含任何代码逻辑。字段分七组：
##   渲染模式 / 音色 / 音区 / 语速语调 / 音阶 / 文本解析 / 表现装饰 / 一致性。
##
## 一致性关键：seed。同一 seed + 同一文本 → 永远同一旋律（"静态口音"的来源），
## 也因此可以在 MusicSpeech 层做整句缓存。
## ============================================================================
class_name VoiceConfig
extends Resource


## 音色枚举（对应合成引擎的波形 / 低通组合）
enum Instrument {
	SOFT_SINE, # 最干净的"嗓音"正弦，柔和
	WOODWIND, # 柔木管感（锯齿 + 正弦混合，深低通）
	BRASS, # 明亮铜管（锯齿为主，中低通；低音区沉重）
	PULSE, # 方形脉冲（八位机 / 轻快小角色）
	PULSE25, # 25% 占空比方波：更亮、更"芯片颗粒"
	SAW, # 纯锯齿：合成器主打音色，明亮穿透
	ORGAN, # 正弦 + 八度叠加 + 少量锯齿：教堂管风琴
	FLUTE, # 近乎纯净的正弦 + 少量泛音：通透长笛
	STRINGS, # 锯齿主导 + 正弦：弦乐群感
	OBOE, # 锯齿 + 强二次谐波：簧片 / 双簧管
	BELL, # 正弦 + 高次泛音：钟琴 / 铃声
	BASS_SAW, # 重锯齿 + 深低通：低音铺垫
}

## 分词方式：
## AUTO：自动——汉字/假名/谚文逐字一音；拉丁字母（含希腊/西里尔）按词拆音节；中英混合也正确。
## CJK：强制逐字（任何字符一音，兼容旧行为）。
## LATIN：强制按词（拉丁词按元音簇拆音节）。
enum TextMode {
	AUTO,
	CJK,
	LATIN,
}

## 渲染模式：
## SPEECH —— 逐音节"唱出文字"（原版行为；每个音节一个短音符，保留打字机质感与语速特征）。
## MELODY —— 乐句作曲：每个分句生成一个乐句（节奏型 + 休止 + 动机游走 + 终止式），
##           句尾标点（。？！…) 仍决定句尾声调走向，不再逐音节对应。
enum RenderMode {
	SPEECH,
	MELODY,
}


@export_subgroup("音色组")
@export var instrument: Instrument = Instrument.SOFT_SINE

@export_subgroup("音区组")
## 基准音高（MIDI，60=C4）
@export_range(36, 96) var base_midi := 64.0
## 相对基准可上探的半音数（音域）
@export_range(4, 24) var pitch_range := 10.0

@export_subgroup("语速语调组")
## 每音节基础时长（秒，决定语速）
@export_range(0.05, 0.5) var tempo := 0.16
## 陈述句下倾强度（句尾语气）
@export_range(0.0, 3.0) var fall := 1.0
## 重读音节上跳幅度
@export_range(0.0, 3.0) var emphasize := 1.0

@export_subgroup("音阶组")
## 默认五声音阶；可换大调 [0,2,4,5,7,9,11] / 小调 [0,2,3,5,7,8,10]，或自订音阶
@export var scale: PackedInt32Array = PackedInt32Array([0, 2, 4, 7, 9])

@export_subgroup("文本解析组")
@export var text_mode: TextMode = TextMode.AUTO

@export_subgroup("渲染模式组")
## SPEECH：逐音节语音（原版行为）；MELODY：模板化乐句 + 语调
@export var render_mode: RenderMode = RenderMode.SPEECH

@export_subgroup("旋律模式组")
## 旋律总时长目标（秒，0.5 ~ 2.0，默认 1.8）：
## MELODY 输出恒在 0.5 ~ 本值之间。文本长度不再拉长旋律——
## 分句少则片段宽舒，分句多则片段压缩，超长文本落实到音律上也只是一小段。
@export_range(0.5, 2.0) var melody_duration := 1.8
## 变奏度（0 ~ 1，默认 0.5）：同文本同 seed 下，决定模板移调幅度与节奏抖动程度。
## 越高越多样；恒以同 seed + 同文本 → 永远同变体。
@export_range(0.0, 1.0) var melody_variation := 0.5

@export_subgroup("表现装饰组")
## 颤音频率（0 关闭）
@export var vibrato_hz := 5.2
## 颤音深度
@export_range(0.0, 0.02) var vibrato_amt := 0.004
## 音符间滑音秒数（"像唱出的人声"关键）
@export_range(0.0, 0.2) var glide := 0.045
## 断奏程度（0 连奏 ~ 1 短促）
@export_range(0.0, 1.0) var staccato := 0.15

@export_subgroup("一致性")
## 随机种子（同 seed + 同文本 → 同旋律）
## 为避免撞关键字，名字上繁琐了一些
@export var random_seed := 0


## ============================================================================
## 编辑器预览（仅供 addons/voice_preview 插件使用，不写入 .tres）
## ============================================================================
@export_group("编辑器预览")
## 试听文本
@export_custom(PROPERTY_HINT_MULTILINE_TEXT, "", PROPERTY_USAGE_EDITOR)
var preview_text := "你好，世界。"
