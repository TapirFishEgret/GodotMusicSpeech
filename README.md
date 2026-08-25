# GodotMusicSpeech — 旋律语音合成器（Melodic Speech Synthesis）

把一个 **Godot 4** 项目里的文本「唱」出来的纯代码语音合成器。给每个角色配一张口音参数表（`VoiceConfig`），输入一段话，输出一段有限长度的旋律音频（`AudioStreamWAV`），可直接播放。

**定位：文本 → 乐谱 → 波形。** 无任何外部音频素材；44.1kHz / 16bit 单声道 PCM 全部由 GDScript 逐采样实时合成（非采样回放、非 TTS 拼接）。

## 特性

- **规则驱动的旋律生成**，不靠口音参数堆砌——「防刺耳五规则」保证输出天然是可听的旋律：
  1. **音阶量化**：所有音高吸附到 `VoiceConfig.scale`（默认五声音阶 `[0,2,4,7,9]`）
  2. **步进限制**：相邻音节音高差 ≤ 3 半音（语音是滑的不是跳的）
  3. **音域钳制**：整句落在 `base_midi ± 音区` 内
  4. **句尾形状**：陈述 / 省略句尾落主音，疑问句尾上挑，感叹句尾高收
  5. **滑动发声**：音符间 portamento（滑音）+ 小颤音，抹掉机械感
- **四种内置音色**：`SOFT_SINE`（柔和正弦）· `WOODWIND`（木管）· `BRASS`（铜管）· `PULSE`（8-bit 方波）
- **口音一致性**：同 `seed` + 同文本 → 永远同旋律，即「角色静态口音」，也是整句缓存命中率的来源
- **编辑器试听插件**：Inspector 里直接输入文本点「试听播放」，预览不写回 `.tres`
- **文本预处理**：自动剥离 BBCode（`RichTextLabel` 原文可直接传入）、按标点切句、空格/换行按呼吸停顿处理

## 快速开始

把 `MusicSpeech` 作为 Autoload 已在本项目配置好，任何脚本里直接调用：

```gdscript
# 纯渲染（带整句缓存）：返回 AudioStreamWAV
var wav: AudioStreamWAV = MusicSpeech.render(config, "你好，世界。")

# 渲染并播放
MusicSpeech.speak(config, "这句话会被唱出来。")

# 清空缓存
MusicSpeech.clear_cache()
```

渲染失败（空文本 / 空口音配置）返回 `null`，可安全判空。

## VoiceConfig — 口音资源

每个角色一张表，字段分四组，合成时完全由资源描述「嗓音」，不含任何代码逻辑：

| 分组 | 字段 | 说明 |
|---|---|---|
| 音色组 | `instrument` | 四选一音色（见上） |
| 音区组 | `base_midi` | 基准音高（MIDI，60 = C4，范围 36–96） |
| 音区组 | `pitch_range` | 相对基准可上探的半音数（音域） |
| 语速语调 | `tempo` | 每音节基础时长（秒，决定语速） |
| 语速语调 | `fall` | 陈述句下倾强度（句尾语气） |
| 语速语调 | `emphasize` | 重读音节上跳幅度 |
| 音阶组 | `scale` | 默认五声 `[0,2,4,7,9]`；可换大调 `[0,2,4,5,7,9,11]` 或小调 `[0,2,3,5,7,8,10]`，或自订 |
| 表现装饰 | `vibrato_hz` / `vibrato_amt` | 颤音频率（0 关闭）/ 深度 |
| 表现装饰 | `glide` | 音符间滑音秒数（「像唱出的人声」的关键） |
| 表现装饰 | `staccato` | 断奏程度（0 连奏 ~ 1 短促） |
| 一致性 | `random_seed` | 同 seed + 同文本 → 同旋律 |

示例资源见根目录 `test_voice_config.tres`。

## 句式与标点

- **句尾标点**决定句型：`。 .` 陈述（落主音）、`？ ?` 疑问（尾上挑）、`！ !` 感叹（高收）、`… ~ ～` 省略（缓落），并附带不同句间停顿时长
- **句中停顿**：`， 、 , ; ； : ：` 产生短呼吸
- **多行 / 换行**：视为小句尾呼吸；空格与 Tab 跳过、不产生音节

## 目录结构

```
autoload/tools/music_speech/
    music_speech.gd      MusicSpeech 自动加载：渲染核心 + 缓存 + 播放
    music_speech.tscn    Autoload 场景
scripts/resources/
    voice_config.gd      VoiceConfig 口音配置资源
addons/voice_preview/
    voice_preview_plugin.gd / voice_preview_inspector.gd / preview_panel.gd
                         编辑器 Inspector 试听插件（仅对 VoiceConfig 生效）
test_voice_config.tres   示例口音资源
project.godot            项目配置
```

## 环境要求

- Godot **4.7**（`project.godot` 标注 `Forward Plus`、`Jolt Physics`，Windows 渲染使用 D3D12）
- 脚本为纯 **GDScript**，无外部依赖、无需打包音频素材

## 工作原理（简述）

1. **文本 → 乐谱**：`_notes_from_text()` 按标点切句、逐音节分配音高与时长（含随机抖振），套用句尾形状 → 步进约束 → 音域钳制 → 音阶量化
2. **乐谱 → 波形**：`_synth()` 以 44.1kHz 逐采样合成：当前活跃音符 → 滑音插值 → 颤音调制 → 音色波形生成 → 低通滤波与包络 → 16bit PCM
3. **缓存**：整句以 `seed ^ text.hash()` 为键缓存，FIFO 淘汰，上限 128 条