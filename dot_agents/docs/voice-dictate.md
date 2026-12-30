# voice-dictate（ASR 语音听写）

> 模型/引擎在仓库外：`~/.local/share/voice-dictate/`（chezmoi 只管入口脚本）。
> 安装/修复：`~/.local/bin/voice-dictate-install.sh`（手动执行，chezmoiscripts 永不自动跑）。

## 架构链路

```
Caps（keyd overload(voice, noop)：按住激活 voice 层，点按不输出键）
  → keyd listen 层进出沿（+voice/-voice）→ ~/.local/bin/voice-dictate-hotkey listen（常驻桥接）
  → 自身 press/release（轻量手势识别：点按切换 / 按住说话，见「快切键」；按手势调用下行 start/stop）
  → ~/.local/bin/voice-dictate（只做编排/状态/UI；start/stop 方向性命令，
    stop 异步 detach __finish 收尾）
  → voice-dictate-session.py（后台 helper：ffmpeg pulse 16k mono PCM 录音、
    Cohere 能量分块/预览、写 preview.json 草稿；独立电平线程写 levels.json；
    本进程不加载 sherpa/onnxruntime 库）
    → voice-dictate-preprocess.py --worker（每会话一个子进程、ffmpeg 启动后
      异步拉起：Silero VAD v5 ONNX + CAM++ 说话人嵌入 + DPDFNet 降噪；
      经帧协议 RPC 提供，两条 lane 并行）
  → ewwstate dictate collector（0.05s 轮询 preview.json + levels.json，
    发布 dictate/dictate_bars 双 topic，按状态驱动 pill/卡片双窗口）
  → finish 时 bash 消费 .final-raw/.final-llm，否则整段回退（仍先过预处理 CLI）
  → transcribe-cli（transcribe.cpp，纯 CPU，只做 ASR）−m <MODEL> −l zh --style clean
  → L1 后处理（热词/口语规范化）→ xclip + xdotool 粘贴（焦点校验）
```

- 入口：`dot_local/bin/executable_voice-dictate` + `executable_voice-dictate-session.py`
  （+ 可选 LLM helper `executable_voice-dictate-llm`）+ 快切键入口
  `executable_voice-dictate-hotkey`（部署为 `~/.local/bin/voice-dictate-hotkey`，
  i3 登录自启其 `listen` 桥接监听 keyd 层事件再驱动 press/release，
  手势语义见下节）。
- 取消：Caps 按住时按 Esc，keyd voice 层把 `esc` 映射为 Scroll_Lock
  （吞掉原 Esc），i3 的 `Scroll_Lock` 绑定 → `voice-dictate cancel`
  （丢弃本次录音，不转写、不动剪贴板）。录音中按下 Caps 只记 `stop_pending`、
  松开才 `stop`，故按住期间 Esc 仍能先行抢占取消（见「快切键」）。
- 三层边界：`transcribe.cpp/transcribe-cli` 只做 ASR；sherpa-onnx 预处理域
  （Silero VAD v5 ONNX + CAM++ + DPDFNet）只在预处理 worker 子进程内加载；
  bash/helper 只做编排、状态与 UI，helper 永不直接加载 sherpa。
- 会话预处理：`executable_voice-dictate-preprocess.py`（部署为
  `~/.local/bin/voice-dictate-preprocess.py`）；会话主簇自动锚定、无持久声纹，详见下节。
- 引擎：`~/.local/share/voice-dictate/transcribe.cpp/build/bin/transcribe-cli`，无 GPU 参数纯 CPU。
- VAD：唯一真源是 worker（及 `--vad-only` CLI 进程）内的 Silero VAD v5 ONNX
  （`$BASE/models/silero_vad_v5.onnx`，见「VAD 单一真源」）；helper/HUD/静音门控
  不再直接调用 ASR 引擎的 VAD，缺失/失败自动降级（不阻断转写）。
- HUD：eww `dictation.yuck` 双窗口 + `dictate` collector（见「HUD 双态/实时声波」）。
- 契约不变：`preview.json` / `levels.json` / `.final-raw.txt`+`.final-raw.meta`
  字段与状态语义不变（预处理诊断仍在既有可选字段内）。

## 快切键（点按切换 / 按住说话）

keyd 系统配置把 `capslock = overload(voice, noop)`：按住 Caps 激活 `voice`
层、松开失活，点按不输出任何键（CapsLock 功能有意丢弃）。常驻的
`voice-dictate-hotkey listen` 桥接监听 `keyd listen` 的层进出沿
（`+voice`/`-voice`），转换为自身 `press`/`release` 事件，由同一脚本的
既有手势状态机在空闲按下时立即开始、录音中按下只记 `stop_pending` 并在
松开时停止，松开时按按下时长区分手势
（点按保持 / 按住收尾），再调用 `voice-dictate` 的方向性命令：

| 手势 | 语义 | 调用 |
|---|---|---|
| 点按（press→release < `VD_HOLD_MS`，默认 300ms） | 切换模式：空闲按下即开始录音并保持，录音中再点按按下只记 `stop_pending`、松开才停止并转写（等待松开确认时长；期间按 Esc 可被 cancel 抢占） | 空闲 `start`；录音中松开时 `stop` |
| 按住（按住 >= `VD_HOLD_MS` 后松开） | 按住说话：按下立即 `start` 开始录音（不等到阈值），松开时按时长判定，>= 阈值则停止并转写 | 按下立即 `start`；松开且 >= `VD_HOLD_MS` 时 `stop` |
| Caps+Esc（voice 层内 Esc→Scroll_Lock） | 取消：丢弃本次录音（不转写、不动剪贴板）；录音中已按下 Caps（`stop_pending`，`stop` 尚未发出）时按 Esc 仍可抢占，取消后状态改写为 `ignored`，松开不误 `stop` | `voice-dictate cancel`（i3 `Scroll_Lock` 绑定触发） |

实现要点：

- listen 桥接（只做事件桥接，不重新实现手势逻辑）：单实例锁
  `$STATE_DIR/hotkey.listen.lock`（flock -n，已有实例则 exit 0）；解析
  `keyd listen` 输出，`+voice`（inactive→active）调自身 `press`、
  `-voice`（active→inactive）调自身 `release`，忽略 `/` 布局行与其他层的
  +/- 行，重复沿不重复触发（维护 active 状态）。keyd 因重启/异常 EOF/退出
  断开时，active 则先调 `release` 清理，sleep 约 0.5s 后重连循环；调用自身
  与 `keyd listen` 时关闭单实例锁 fd（`6>&-`），防长命子进程继承锁。
  keyd 路径可用 `KEYD_BIN` env 覆盖（默认 `keyd`，便于测试 fake，
  无需真实 keyd 服务）。
- hotkey 脚本只做手势状态机，不录音/不转写：状态写 `$STATE_DIR/hotkey.state`，
  并发保护用 `$STATE_DIR/hotkey.lock`；长按自动重复（auto-repeat）只更新状态、
  不重复触发 `start`/`stop`。空闲按下即调用 `start`；录音中按下只记
  `stop_pending`、松开才调用 `stop`（延迟 stop，为 Caps+Esc cancel 留窗口：
  期间 cancel 成功会把状态改写为 `down=1`/`action=ignored`，松开 release
  不误 `stop`、不转写不粘贴），阈值 `VD_HOLD_MS`（默认 300ms）只在松开时判定：< 阈值保持点按切换、>= 阈值按住说话收尾。
- `voice-dictate` 方向性命令：`start` 只开始、`stop` 只停止；`stop` 异步
  detach 内部子命令 `__finish` 执行终稿（转写/粘贴）并快速返回，抬手不等待转写完。
  `$STATE_DIR/lock` 的 flock 从 `start`/`__finish` 一直持有到终稿完成，
  处理中（processing）再来的 `start`/`stop` 被安全拒绝/忽略，不并发开两轮；
  `cancel` 同样持 `$STATE_DIR/lock` 与 `start`/`stop`/`__finish` 互斥。
  收尾的 xclip 调用必须带 `9>&-`：`xclip -i` 会常驻服务选区，若继承 fd9 锁
  会让后续 `start` 永远被拒（实机踩坑后修复，测试有静态断言）。
  录音取消时对快切助手手势状态的处理分两种：语音键未按住则删除
  `hotkey.state`；若仍按住（`hotkey.state` 中 `down=1`）则不删除，改写为
  `down=1`/`action=ignored`——保留按下状态防自动重复 press 再次触发 `start`，
  松开时按 ignored 收尾、不误停。
- HUD/`preview.json`/`levels.json` 契约不变：手势只改变入口编排，
  `starting`/`recording`/`processing` 与终态、声波、粘贴校验均沿用原链路。
- 取消为什么不用 Fn+Esc：本机 ASUS 的 Fn 键由 EC（嵌入式控制器）直接消费，
  `/proc/bus/input/devices` 不声明 `KEY_FN`/`KEY_FN_ESC`，Fn+Esc 是固件 FnLock，
  操作系统根本收不到该事件，无法绑定为取消键，故改为 Caps+Esc：keyd voice 层
  把 Esc 映射为 Scroll_Lock，i3 绑定 Scroll_Lock 到 cancel。

## HUD 双态/实时声波（方案 C）

底部居中 HUD 分两个窗口，位置都由 collector 按目标窗口所在显示器摆放
（焦点窗口 → 指针 → 主显示器兜底），纯展示、不抢焦点：

| preview.json 状态 | 窗口 | 内容 |
|---|---|---|
| `starting`/`recording` | `dictation-pill` 胶囊（560×68@168） | 频谱波形（`starting` 也显示静态波槽）+ 状态标签；计时与 `live_tail` 仅 `recording` 显示 |
| `processing` | 同一胶囊 | 波形槽换三点 spinner（同尺寸槽位，胶囊不跳动）+ 状态标签；不显示计时/live_tail 滚动尾 |
| `done`（1.0s）/`copied`（4.0s）/`empty`（1.5s），可见期内 | 同一胶囊 | 静态终端圆点 + 标签（done「已上屏」success、copied「已复制，按 Ctrl+V」ochre、empty「未检测到语音」ochre）；不再弹大卡、不显示正文 |
| `error`（5.0s，可见期内） | `dictation` 大卡（760×224@168） | 精简错误卡：状态行（圆点+标签，无计时/无 hint）+ 错误文本（保留头部 78 字、wrap）。标签动态：含未安装/install →「语音识别未安装」，否则「转写失败」（均 error tone） |
| `cancelled`/`idle`、终态过期 | 都关 | — |

preview 状态契约（collector 只读）：`state` ∈
`starting|recording|processing|done|copied|error|empty|cancelled|idle`；
终态可见时长由 bash `preview_py/preview_transition` 与 helper `visible_for`
三处同步：done +1.0s、copied +4.0s、error +5.0s、empty +1.5s，
active 为 0（持续），cancelled/idle 立即隐藏。成功终态留在录音时已在的
胶囊里（签名不变、不关不重开、无大卡闪烁）。

- collector `dictate` 每 0.05s 轮询 `preview.json`，发布两个 topic：
  `dictate`（派生 JSON，含新增 `live_tail`：committed+tentative 空白折叠后
  取末 16 字，截断时前加省略号）与 `dictate_bars`（12 个 px 高度 JSON 数组，
  默认频谱模式为低→高频 12 带、history 模式为旧→新时间环；yuck 用
  `defpoll 50ms` + `:style min-height` 渲染，底部对齐）。
- 胶囊内声波槽固定尺寸（12 根 bar 宽 + 间隙、高 = `dictateWaveH`），
  processing 的 spinner 复用同槽位，故 pill↔spinner 切换胶囊不缩放。
- DPI token 全部来自 `.chezmoitemplates/eww-sizes` 的 `dictate*` 键：
  168 为权威帧（胶囊 560×68、圆角 34、内边距 18/12、声波高 28/地板 3、
  bar 宽 4/间隙 3、live_tail 字号 16、spinner 点 7），其它档位按 dpi/168 缩放
  （`radiusFull` 除外）；yuck 几何与 collector 的摆放共用同一组 token，
  golden 由 `scripts/tests/render-scale-matrix.sh` 冻结（94 键）。

### levels.json 契约

与 `preview.json` 同目录（`$STATE_DIR`，默认 `~/.local/state/voice-dictate/`），
helper 独立线程以 20Hz 原子写（临时文件 + `os.replace`，无 fsync，失败不影响录音）：

```json
{"schema":1,"session":"<与 preview.session 一致>","ts":<epoch 秒>,"level":0.0,"peak":0.0,"bars":[0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0],"speech":false}
```

- `bars` 恰 12 个 0..1 归一化值（helper 默认 `VD_LEVEL_BARS` 决定条数）：
  默认频谱模式为 12 个对数频段低→高（`VD_LEVEL_BAND_MINHZ`..`MAXHZ` 对数等分
  edges，默认 100…6000Hz）；`history` 模式才为旧→新 RMS 时间环（末位当前帧）。
  `level` 为平滑后标量电平，与 bars 模式无关；
  `peak` 按 0.95**(20/fps) 慢衰减。电平口径：最新 32ms 窗口 RMS → dBFS →
  `clamp((dbfs+60)/40, 0, 1)`；attack 即时跟随，release 按 decay 指数靠拢。
- `speech`（bool，门控后新增）：该帧是否被混合门控判为语音；非语音时
  `level`/`peak`/`bars` 全 0（声波贴地板），见下节。collector 目前不读此字段，
  只消费 `bars`。
- collector 仅在 `starting`/`recording` 消费它，线性映射到
  `dictateWaveFloor..dictateWaveH` px 发布 `dictate_bars`。

### 降级语义

levels 缺失 / 损坏（非 JSON、非对象）/ `schema≠1` / session 不符 /
`|now-ts| > 0.5s`（过期或超前）/ `bars` 为空或超过 64 时，一律降级全地板
（12 根 `dictateWaveFloor`），绝不抛异常、不关 HUD。长度归一化：1..12 左填 0、
>12 只留末 12（最新）。`bars` 内单个非数值/非有限项（字符串、bool、NaN/Inf、
null、对象）只降级该项为 0，其余照常钳制 0..1。processing/终态/idle 本就不消费声波，恒为地板。
门控关时（`VD_LEVEL_GATE=0`）的 `speech` 恒 false 不影响声波；门控开时非语音帧
helper 已写 0 前端无需再判。

### 语音门控（默认开，防底噪波动）

安静时底噪/风扇声也会让裸电平波动，故 `levels.json` 默认先过混合门控：
只有判为语音的帧才输出非零 `level`/`peak`/`bars`，非语音恒 0、声波贴地不抖。
转写本身不受门控影响（门控只管 HUD 电平）。

- 校准：启动后只统计有效音频帧（raw 非空、样本足够、`db > -100`；ffmpeg
  启动空读帧忽略不计），攒满 `VD_LEVEL_CALIB_MS` 对应帧数（默认 200ms、
  钳制 100..2000ms）后冻结：`floor` = 有效帧 dB 的 q25 −1.0dB，钳制
  下限 −75 dBFS、上限随模式：VAD 生效时 −45 dBFS、纯能量模式 −35 dBFS
  （VAD 在场可容忍开机即说话污染校准、防句中闪断；无 VAD 时保留 −35
  上限护噪声，熔断瞬间动态切换并钳回已追踪 floor）；等不到足够有效帧时最长等 2s，超时用已有有效帧估算、
  一帧都没有用默认 −55 dBFS。校准期输出恒 0；之后 floor 自适应：低于
  floor 快跟、低于开门线慢升，环境变吵会慢慢抬高基线。
- 能量双阈值（hysteresis）：当前帧须同时 ≥ `floor + VD_LEVEL_OPEN_DB` 且
  ≥ `VD_LEVEL_ABS_DBFS`，连续 2 帧才开门；开门后帧 ≥ `floor + VD_LEVEL_CLOSE_DB`
  （且 ≥ ABS）续杯 hangover，低于关门线且 hangover 用完才关门。
- Silero VAD 确认（worker 可用且 `VD_LEVEL_VAD=1` 时）：开门瞬间起慢线程对近窗音频
  经 worker 的 VAD lane（独立 handle，只读短请求）跑同一 Silero v5 ONNX，命中给
  `VD_LEVEL_VAD_LATCH_MS` 锁存保持开门；起声宽限 `VD_LEVEL_ONSET_GRACE_MS`（上限 1200ms）
  内未被确认则强制关门并进入 0.5s cooldown，压住“大嗓门噪声误开”。纯音/噪声会被
  VAD 判非语音，不驱动声波。HUD 请求用短超时（`VD_LEVEL_VAD_TIMEOUT_S` 默认 1.5s）。
- VAD 失败熔断：只有 worker RPC 的致命失败（死亡/缺模型/超时/异常，含
  `dead`/`missing`/`broken`）或连续普通错误 ≥3 次才算失败（worker 正常返回
  空 segments 是正常负结果、清零连败）；计数/致命错误置 `vad_broken`、helper
  stderr 只记一行 `level vad broken ...` 后停止调用 VAD，后续自动回退纯能量门控
  （不强制关门），真人声声波照常工作。worker 本身在本会话已熔断的，由同一 breaker 收口。

降级：`VD_LEVEL_VAD=0`、worker/模型/库缺失或已熔断 → 纯能量门控（上面双阈值）
照常生效，只是没有 VAD 二次确认/强制关门；`VD_LEVEL_GATE=0` → 完全旧裸电平
（底噪会重新让声波波动，`speech` 恒 false）。

### 频谱模式（默认）与 per-band AGC

- 仅门控开且 `speech=True` 时计算：取现有 512 点（32ms）窗加 Hann，
  做 radix-2 FFT 后对每个对数频段取带内 bin 平均功率（edges 对数等分
  `100…6000`，空带至少 1 bin 兜底），标定 `cal=-20log10(sum(hann)/2)` 使各等幅
  纯音峰值 band 增益一致（±6dB 内）；值 = `(band_dB − floor)/VD_LEVEL_BAND_SPAN_DB`
  （默认 35dB 满量程）钳 0..1，再经 release 平滑（attack 即时、release
  系数 `VD_LEVEL_BAND_REL` 默认 0.85 按 50ms 标定、按 `rel**(20/fps)` 换算）。
- 每带独立底噪 floor：初值 −65 dBFS，只在 speech 帧更新（向下快
  0.05/向上慢 0.002、按 FPS 换算），钳制 [`VD_LEVEL_BAND_FLOOR_LO`,
  `VD_LEVEL_BAND_FLOOR_HI`]（默认 −75..−40），跨语句保留；非 speech 帧
  bars 全 0 且频谱 state 重置（floor 不重置）。
- `level`/`peak` 仍为标量 RMS 平滑（语义不变）；`VD_LEVEL_GATE=0` 时频谱
  不算、bars 回旧历史环；`VD_LEVEL_BARS_MODE=history` 完全回退旧环。

### VD_LEVEL_* 环境变量（helper）

| 变量 | 默认 | 钳制/语义 |
|---|---|---|
| `VD_LEVELS` | `1` 开 | `0/false/no/off` 为关：不起电平线程、不生成 `levels.json`（HUD 声波恒地板） |
| `VD_LEVEL_FPS` | `20` | 写盘帧率，钳制 5..60 |
| `VD_LEVEL_BARS` | `12` | bars 条数（频谱带数/历史环长度），钳制 4..32；collector 会把 1..64 长度归一化到 12（短左填、长留末 12），超过 64 才整段降级全地板，改此值非 12 仍能显示（频段时间窗/带宽变） |
| `VD_LEVEL_BARS_MODE` | `spectral` | `spectral`=12 段对数频谱（默认），`history`=旧 RMS 时间环，未知值回退 spectral；`GATE=0` 时恒 history 语义 |
| `VD_LEVEL_BAND_MINHZ` | `100` | 最低频段边沿（Hz）；坏带宽（MIN≥MAX/≤0/MIN>4000/MAX>8000）整体回退默认 100/6000，调高会丢低频能量 |
| `VD_LEVEL_BAND_MAXHZ` | `6000` | 最高频段边沿（Hz）；与 MINHZ 一起判定坏带宽回退默认，调低会压高频带宽 |
| `VD_LEVEL_BAND_SPAN_DB` | `35` | 频谱满量程（dB，floor→满格），钳 10..80；调小更灵敏易饱和、调大更平缓 |
| `VD_LEVEL_BAND_FLOOR_LO` / `HI` | `-75` / `-40` | per-band floor 钳制下/上限，LO/HI 各钳 −100..−10 且强制 HI≥LO+5；逆序会被拉平 |
| `VD_LEVEL_BAND_REL` | `0.85` | 频谱 release 系数（0<v≤1，按 50ms 标定换算），非法回退 0.85；调大衰减慢、闪烁少但拖尾长 |
| `VD_LEVEL_DECAY` | `0.8` | release 保留系数，须 `0 < v ≤ 1`（非法回退 0.8）；按 50ms 帧标定，实际每帧用 `decay ** (20/fps)` 换算保时间常数一致；target=0 时即 `level *= decay_eff` |
| `VD_LEVEL_GATE` | `1` 开 | `0` 关门控恢复旧裸电平（`speech` 恒 false；非语音帧保留旧衰减语义） |
| `VD_LEVEL_OPEN_DB` | `12` | 开门 SNR 阈值（dB，相对自适应 floor），钳制 3..40；调小更灵敏、调大更抗噪 |
| `VD_LEVEL_CLOSE_DB` | `7` | 关门滞回阈值（dB），钳制 0..OPEN−1；与 OPEN 拉开防临界抖动 |
| `VD_LEVEL_HANGOVER_MS` | `350` | 开门后掉到关门线下仍保持开门的时长（按 fps 换帧），尾音不被切断 |
| `VD_LEVEL_ABS_DBFS` | `-50` | 绝对电平下限（dBFS），钳制 −90..−20；低于此绝不开门，防极安静房间底噪误开 |
| `VD_LEVEL_CALIB_MS` | `200` | 校准时长（有效帧口径，忽略 ffmpeg 启动空读帧），钳制 100..2000；等有效帧上限 2s，超时用已有帧估算/默认 floor −55。落盘 floor=q25−1.0dB，钳制下限 −75、上限 VAD 生效 −45/纯能量 −35；开头即大声仍可能抬高 floor，VAD 模式下影响较小、纯能量可调大至 2000 留够底噪样本 |
| `VD_LEVEL_VAD` | `1` 开 | worker VAD 确认开关；`0` 或 worker/模型缺失 → 纯能量门控 |
| `VD_LEVEL_VAD_THRESHOLD` | `0.5` | 经 worker VAD lane 的概率阈值，钳制 0..1（空/非法回退 `VD_VAD_THRESHOLD`）；调小易确认人声、也易误确认 |
| `VD_LEVEL_VAD_TIMEOUT_S` | `1.5` | HUD 电平 VAD 短 RPC 超时（秒）；超时按失败计数/熔断处理，最终回退纯能量 |
| `VD_LEVEL_VAD_WINDOW_MS` | `500` | VAD 取窗时长，下限 1600 样本（100ms） |
| `VD_LEVEL_VAD_HOP_MS` | `250` | VAD 复跑间隔，下限 50ms；调小确认更快、CPU 更高 |
| `VD_LEVEL_VAD_LATCH_MS` | `750` | VAD 命中锁存时长，下限 100ms；拉长可容忍句中停顿 |
| `VD_LEVEL_ONSET_GRACE_MS` | `1000` | 未被 VAD 确认的强制关门宽限，钳制 200..1200ms；调大起声更宽容、误开停留更久 |


## 架构与数据流（预处理 v2）

三层严格隔离：

1. **ASR 层（只做识别）**：`transcribe.cpp` 的 `transcribe-cli` + Cohere GGUF，纯 CPU。
   不承担 VAD/降噪/说话人判定。
2. **sherpa-onnx 预处理域（隔离子进程）**：Silero VAD v5 ONNX + CAM++ 嵌入 + DPDFNet
   降噪只在 `voice-dictate-preprocess.py` 内加载（ctypes + sherpa-onnx C API）。
   会话中由 helper 以 `--worker` 模式每会话拉起一个 worker 子进程；
   bash 静音门控与整段/file/dry 回退则以同脚本的短命 CLI 进程
   （`--vad-only` / `--input`+`--output`）调用，命令行仍不经过 ASR 引擎 VAD。
3. **编排层（bash/helper）**：录音、切块、预览/终稿状态、HUD 与粘贴。helper 本进程
   只 `import` 预处理模块取 `PreprocessClient` 类（惰性，不加载 sherpa 库），
   所有 VAD/chunk/preview/finalize 都走 worker RPC；helper 进程 maps 中不应出现
   sherpa/onnxruntime（隔离验收项，见「验收」）。

数据流：

```
ffmpeg PCM ──► helper 缓冲 ──┬─► 电平线程 ─► levels.json（HUD 波形）
                              │      └─（开门时）worker VAD lane 短 RPC 确认
                              ├─► 分块 ─► worker chunk RPC ─► transcribe-cli ─► committed
                              ├─► 预览窗 ─► worker preview RPC ─► transcribe-cli ─► tentative
                              └─► 收尾 finalize RPC 校验 ─► .final-raw/.final-llm（或整段回退）
bash finish：先 silence_gate_check（preprocess --vad-only + 峰值双条件）
              再消费 .final-raw/.final-llm；缺失/不匹配走 transcribe_wav
              （仍先 preprocess --input/--output 等长处理）
```

契约冻结点（本轮不变）：`preview.json`、`levels.json`、
`.final-raw.txt`/`.final-raw.meta` 的字段与可见期语义、dry 的 `raw:/l1:` stdout。

### VAD 单一真源（Silero VAD v5 ONNX）

全部 VAD 判定只认一份实现：worker 内 `SileroVadAdapter`（bash `--vad-only`
是它的短命 CLI 入口）。旧的 ASR 引擎 GGUF VAD 已移除，不再是默认或依赖
（历史 golden 仅用作 IoU 对照基线，见「验收」）。

| 项 | 值 |
|---|---|
| 模型 | `$BASE/models/silero_vad_v5.onnx`（`$BASE=~/.local/share/voice-dictate`） |
| 来源 | https://github.com/snakers4/silero-vad/raw/refs/tags/v5.0/files/silero_vad.onnx |
| 大小 / sha256 | 2,313,101 B · `6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396` |
| 许可 | MIT |
| 默认参数 | threshold `0.5`、min_silence `0.15s`、min_speech `0.25s`、max_speech `20s`、固定 `window_size=512`、线程 `1` |
| 环境覆盖 | `VD_VAD_MODEL`、`VD_VAD_THRESHOLD`、`VD_VAD_MIN_SILENCE_S`、`VD_VAD_MIN_SPEECH_S`、`VD_VAD_MAX_SPEECH_S`、`VD_VAD_TIMEOUT_S`（RPC 超时，见下；`VD_RPC_VAD_TIMEOUT_S` 优先于后者） |

喂入契约（不可放宽）：每次请求先 Reset+Clear；样本只能以恰好 512 个 float
的窗喂入（16kHz s16le 先转 float），尾部不足一窗零填充成整窗；全部喂完
Flush 再 drain 全部 segment。禁止整缓冲一次性喂入（测试以单喂入点静态门禁
+ monkeypatch 断言长度/尾窗零填充）。两条 lane 各持独立 adapter handle：
VAD lane 的 handle 按 threshold 缓存，heavy lane 另持一个 handle 供
`SessionPreprocessor` 内部切段，两者互不串扰。

各调用方语义（同一真源，不同容错面）：

- helper `run_vad`：返回 `None` = 不可用（worker 不可用/模型缺失/熔断/超时/出错）
  → 调用方退回未裁剪；返回 `[]` = 确无语音（正常负结果）。熔断后快速返回
  `None`，本会话不再尝试重启 worker。
- HUD 电平确认：慢线程经 VAD lane 短超时（默认 1.5s）请求；成功清零连败，
  致命类（dead/missing/broken）立即熔断、普通错误连败 ≥3 次熔断，之后纯能量
  门控接管（不强制关门）。详见「语音门控」节。
- bash `silence_gate_check`：调 `preprocess --vad-only --input <wav>`（timeout 30s，
  stderr 落 `$VD_STATE_DIR/.vad.err`），解析一行 JSON
  `{"ok":true,"segments":[[s,e],…],"count":N,"detected":bool}`：
  `count>0`/有段/`detected=true` → `some`；`count==0`/空段/`detected=false` → `none`；
  rc≠0 或解析失败 → `unavailable`。双条件阈值不变：`none` 且峰值 <0.002（约 −54dBFS）判静音；
  `unavailable` 时更严须峰值 <0.001 且 RMS <0.0002。峰值探针失败恒 `peak=1`，绝不判静音。
  `VD_SILENCE_GATE=0` 可整关。

### Worker 隔离与帧协议

会话 worker 生命周期（`PreprocessClient` / helper 封装）：

- 每会话恰一个 worker；ffmpeg 启动后 helper 异步 spawn（就绪探针在独立线程
  poll `ping`），录音不等模型加载。启动重试有限（共 3 次尝试，退避 0.25s/0.5s），
  每轮探针 ping 超时上限 `VD_PREPROCESS_READY_TIMEOUT_S` 默认 15s；全部失败 → 本会话熔断降级，
  不阻断录音/转写。
- 会话中崩溃/挂死/超时：RPC 致命异常（死亡、EOF/desync、`RpcTimeout`、`RpcError`
  中的传输类）即熔断本会话（`pp_broken`），后续调用快速降级；**不做中途重启、
  不做有状态续跑**（会话聚类状态只存在于 worker 内存，重启会丢锚点/质心）。
  下一会话全新 spawn。`VD_PREPROCESS=0` 时 worker 仍可只服务 VAD（HUD/裁剪）。
- 关闭：helper 先发 `shutdown` RPC（grace 5s）→ SIGTERM 等 2s → SIGKILL 等 5s →
  reap；RPC 回复 `{"bye":true}` 后 worker 自退出。worker 读到 stdin EOF 也直接退出
  （`--worker < /dev/null` 干净退出 0）。
- 收尾分工：helper shutdown 在 wait_drain 后调用 worker `finalize` 校验；
  `ok=False`、或 enabled 且 `matches_chunks=False`、或曾 ready 后死亡/超时 →
  不写 ready 的 `.final-raw`/`.final-llm`，bash 走整段回退。例外：worker 从未
  ready（模块缺失/启动全败）时本会话全程原始音频，chunked 终稿仍可信，只降级
  预处理本身（与缺模块基线一致，见降级表）。

帧协议（stdin/stdout 二进制，stdout 只承载帧，日志一律 stderr）：

```
uint32 LE header_len │ compact UTF-8 JSON header（≤1MiB，含 payload_len）│ raw payload（s16le PCM，≤64MiB）
```

- 请求 header：`{"id":<int>,"op":<str>,"payload_len":<int>,…op 参数}`；
  回复 header：`{"id":…,"ok":bool,"result":…|null,"error":null|{"code","msg"}}`。
- reader 线程按 `id` 解复用，支持并发调用方；超时后迟到回复按 id 丢弃、流自同步。
- 操作：`ping`（pid/uptime/各 handle load_ms）、`vad`（payload=PCM，result=segments+detected）、
  `chunk`/`preview`（payload=PCM，回复等长 PCM + `info`）、`finalize`（result=`info`）、
  `shutdown`；`embed`/`denoise` 仅内部诊断（会话管线直接在 heavy lane 内调用同名逻辑）。
- 双 lane：VAD lane 独立单线程 executor + 独立 handle（锁内串行同一 handle）；
  heavy lane 单线程 executor 跑 `SessionPreprocessor`（CAM++/DPDFNet + 自持 VAD
  adapter），`chunk/preview/finalize/embed/denoise` 在此串行。HUD 短 VAD 不被
  重型任务阻塞（验收数据见「验收」）。
- 错误码：`bad_request`（未知 op/参数非法）、`model_missing`（模型/库加载失败）、
  `worker_error`（其余异常；细节只进 stderr）。客户端异常类型：`RpcError`/`RpcTimeout`/`WorkerDied`。

超时默认（均可由对应 env 覆盖，≤0 回退默认）：

| RPC | 默认 | env |
|---|---|---|
| ping | 1.0s | `VD_RPC_PING_TIMEOUT_S` |
| vad | 2.0s | `VD_RPC_VAD_TIMEOUT_S`（优先）/ `VD_VAD_TIMEOUT_S` |
| chunk | 5.0s | `VD_RPC_CHUNK_TIMEOUT_S` |
| preview | 5.0s | `VD_RPC_PREVIEW_TIMEOUT_S` |
| finalize | 30.0s | `VD_RPC_FINALIZE_TIMEOUT_S`；helper 侧另有 `VD_PREPROCESS_FINALIZE_TIMEOUT_S`（默认 30s）优先透传 |
| HUD 电平 VAD | 1.5s | `VD_LEVEL_VAD_TIMEOUT_S`（helper 侧短超时，不占用上行默认值） |
| worker 就绪 | 15.0s/轮 | `VD_PREPROCESS_READY_TIMEOUT_S`（helper 侧每轮探针 ping 上限，含有限启动重试） |
| 单块预处理预算 | 2.0s | `VD_PREPROCESS_BUDGET_S`（worker 内 `SessionPreprocessor` 预算，超限原子透传） |
| bash 整段/file/dry 预处理 CLI | 30.0s | `VD_PREPROCESS_TIMEOUT_S` |

CLI 模式：`--worker`（帧服务器）、`--vad-only --input <wav>`（打一行 JSON）、
`--input <wav> --output <wav> [--meta <json>]`（等长预处理整文件）。
无旧的后端/隔离双轨开关：VAD 后端与 worker 隔离是唯一路径，不存在可切换的旧实现。

失败降级表：

| 情形 | 行为 |
|---|---|
| worker 未就绪（加载中） | VAD/裁剪等待至多一小段宽限后按不可用；chunk/preview 宽限未到则原样透传；不报错阻断 |
| worker 启动全败 / 模块缺失 / `VD_PREPROCESS=0` | 会话熔断标记，但原始音频转写照常（`VD_PREPROCESS=0` 时 VAD 仍走 worker；其余 RPC 跳过）。基线逐字/字节一致 |
| worker 崩溃/挂死/超时/RPC desync | 本会话熔断：跳过预处理与裁剪、HUD 回退纯能量；已 applied 的块在终稿校验处拒绝 chunked 结果 → bash 整段回退（整段 CLI 预处理失败再降级原 wav） |
| finalize 拒绝（`ok=False` 或 `matches_chunks=False`） | 不写 ready `.final-raw.meta` → bash 整段回退 |
| 模型缺失（VAD/嵌入/降噪任一） | 对应能力透传；VAD 不可用时 `run_vad=None`，静音门控走更严峰值支路 |
| 单块超预算/异常 | 该块原子透传原 PCM + `info.error`，不提交半成品状态 |

可观测性：worker 日志全部走 stderr（helper 转记进 `$VD_STATE_DIR/.session.log`，
含各 handle `load_ms`、ready/退出行）；熔断只打一行
（`preprocess worker broken (…)` / HUD 侧 `level vad broken …`）；bash 侧落
`.preprocess.err` / `.vad.err`。`--check` 的 `vad5` 行与各资产行是静态核对入口。

## 会话预处理（说话人门控 + 降噪，方案 A）

目标：每次听写只保留“当前对着麦克风说话的使用者”（可以是任意借用者，不绑定设备主人，
无持久声纹/多用户档案），压掉旁边其他人声/电视人声与环境噪声。预处理作用在
PCM/WAV 副本上，不改 ffmpeg 采集链路；所有失败路径都等长透传原音频，绝不静默吞字。

链路（`executable_voice-dictate-preprocess.py`，Python 标准库 + ctypes；会话内只在
worker 子进程里跑，整文件模式是短命 CLI）：
1. `sherpa-onnx` C API（`libsherpa-onnx-c-api.so` + `libonnxruntime.so`，先载 onnxruntime）
   提取 CAM++ 说话人嵌入（`campplus_zh.onnx`，192 维，L2 归一化，2 线程；模型/库惰性加载缓存）。
2. Silero VAD 切语音段，再把每个 VAD 段等分为 <=`VD_PREPROCESS_SUBWIN_S`（默认 2.5s）的窗；
   窗长 <1.0s 不建簇/不更新质心，1.0–1.5s 只聚类不静音。
3. 贪心 leader 聚类（余弦阈值 `VD_CLUSTER_THRESHOLD=0.50`，质心按时长加权）；主簇评分
   `总时长 × (0.5 + 0.5 × 簇均值RMS / 全簇最大均值RMS)`，要求主簇 share>=
   `VD_PRIMARY_MIN_SHARE`（0.40）且 top/second>=`VD_PRIMARY_MIN_RATIO`（1.25）；不满足或单簇则
   不做静音（全放行）。
4. 静音规则：窗长>=1.5s 且 cos(主簇)<=`VD_REJECT_THRESHOLD`（0.38）且存在另一簇
   cos>=`VD_ALT_CLUSTER_THRESHOLD`（0.55）→ 仅把该窗样本区间零衰减（10ms 淡入淡出），
   输入/输出 PCM 严格等长，保持 cohere 能量切点时间轴；灰区、重叠、短段放行。
5. 降噪：`VD_PREPROCESS_DENOISE=auto`（默认）仅在非语音>=0.5s、SNR（语音RMS/非语音RMS）
   <`VD_DENOISE_SNR_DB`（10dB）且音频<=`VD_DENOISE_MAX_S`（12s，0=不限）时启用；
   DPDFNet baseline + `attenuation_limit_db=12` + 1 线程；输出不足输入长度尾部零填充，再施加
   静音掩蔽；失败/超预算继续用原 PCM（不阻断）。Phase 0 实测 GTCRN 在高噪短句出现改字
   （“红利”→“逢历”），DPDFNet12 未见改字/更稳，故选 DPDFNet；干净/低噪默认不触发。
6. 路径接入：
   - helper 终稿分块经 worker `chunk` RPC 先过滤（等长 applied 才替换），再走原有
     VAD trim（trim 的 VAD 同样经 worker，见「VAD 单一真源」）；预览经 `preview` RPC
     用独立临时锚点（首窗建锚，仅 cos>=0.55 并入、
     <0.40 忽略；按相邻预览窗重叠字节去重累计**新增**一致语音时长，默认
     `VD_ANCHOR_MIN_S=6.0s` 前只放行，之后仅 cos<=0.35 且窗>=1.5s 才静音；旁人先锚错只影响
     预览，终稿用全会话主簇重算，不回溯污染）。
   - helper shutdown 在 wait_drain 后经 worker `finalize` RPC 用全会话窗重聚类并核对
     每个 chunk 实际掩蔽范围；任一范围变化/失败（曾 ready 后死亡同理）→ 不写
     `.final-raw`/`.final-llm`，bash 走整段回退（`transcribe_wav` 的预处理 CLI
     `--input/--output` 用同一会话算法短命进程重跑）。
   - bash `transcribe_wav` 覆盖整段回退/file/dry：先调预处理 CLI 生成等长临时 wav
     （timeout `VD_PREPROCESS_TIMEOUT_S` 默认 30s；失败/超时/空/非法输出降级原 wav；结束清理
     `.preprocess-*.wav`），stdout 仍只有 `raw:`/`l1:`（dry 契约）。
7. 失败/降级：总开关与各层降级见「Worker 隔离与帧协议」的降级表；要点是
   `VD_PREPROCESS=0` 完全关闭（与基线逐字/字节一致，worker 只服务 VAD）；
   libs 或模型缺失、VAD 不可用、预算/异常、`VD_PREPROCESS_BUDGET_S`（默认 2.0s）
   超时 → 等长透传原音频继续转写；
   `.final-raw.meta` 正常时附可选 `preprocess` 诊断字段（schema 不变）；`VD_DEBUG=1` 日志可查
   preprocess 摘要。
8. 已知限制（方案 A 口径）：目标说话人按会话主簇自动判定——旁人说得更多/更响或先开口时
   可能锁错（无新纠错入口，用户取消重录）；重叠说话无法真正分离；VAD 窗短于 1.5s 的旁人
   短插话会放行；旁人与目标音色相近、极短句有风险；不做 VoxLock/TSE、不做持久声纹档案；
   预览与终稿在边界场景可能短期不一致，终稿以完整会话主簇为准。

Phase 0 本机实测（i7-12700H，纯 CPU）：热态 10s 音频 VAD+嵌入+聚类约 0.28s、30s 约 0.44s
（模型冷加载额外约 0.35–0.47s）；DPDFNet12 1 线程 10s≈1.13s、30s≈3.47s（故 auto 限 <=12s）；
16.65s 真实混合夹具整文件预处理 ≈1.05–1.18s；预览单窗热态 71–128ms。验收结果见「验证」节。

预处理环境变量（全部可覆盖；完整表见脚本头注释）：

| 变量 | 默认 | 语义 |
|---|---|---|
| `VD_PREPROCESS` | `1` | 0=关闭全链路预处理（透传） |
| `VD_PREPROCESS_HELPER` | 自动定位 | 显式预处理模块路径（辅助/测试） |
| `VD_SHARPA_LIB_DIR` | `$BASE/sherpa/lib` | sherpa-onnx 共享库目录 |
| `VD_VAD_MODEL` | `$BASE/models/silero_vad_v5.onnx` | Silero VAD v5 ONNX（唯一真源） |
| `VD_VAD_THRESHOLD` | `0.5` | VAD 阈值 |
| `VD_VAD_MIN_SILENCE_S` / `VD_VAD_MIN_SPEECH_S` / `VD_VAD_MAX_SPEECH_S` | `0.15` / `0.25` / `20.0` | min_silence / min_speech / max_speech（秒）；window_size 固定 512、线程固定 1，不可调 |
| `VD_VAD_TIMEOUT_S` | `2.0` | VAD RPC 超时（秒）；`VD_RPC_VAD_TIMEOUT_S` 若设则优先 |
| `VD_RPC_PING_TIMEOUT_S` / `VD_RPC_CHUNK_TIMEOUT_S` / `VD_RPC_PREVIEW_TIMEOUT_S` / `VD_RPC_FINALIZE_TIMEOUT_S` | `1.0` / `5.0` / `5.0` / `30.0` | 对应 worker RPC 超时（秒） |
| `VD_LEVEL_VAD_TIMEOUT_S` | `1.5` | helper HUD 电平 VAD 短 RPC 超时（秒） |
| `VD_PREPROCESS_READY_TIMEOUT_S` | `15.0` | worker 启动探针 ping 每轮超时上限（秒，helper 侧，含有限次启动重试） |
| `VD_PREPROCESS_FINALIZE_TIMEOUT_S` | `30.0` | helper 终稿 finalize RPC 超时（秒） |
| `VD_EMBED_MODEL` | `$BASE/models/campplus_zh.onnx` | 说话人嵌入模型 |
| `VD_DENOISE_MODEL` | `$BASE/models/dpdfnet_baseline.onnx` | 降噪模型 |
| `VD_PREPROCESS_DENOISE` | `auto` | auto/0/1；auto 仅高噪+<=12s 启用 |
| `VD_PREPROCESS_BUDGET_S` | `2.0` | 单块处理预算（秒；超限原子透传） |
| `VD_PREPROCESS_SUBWIN_S` | `2.5` | VAD 段等分窗长上限（秒） |
| `VD_CLUSTER_THRESHOLD` / `VD_REJECT_THRESHOLD` / `VD_ALT_CLUSTER_THRESHOLD` | `0.50` / `0.38` / `0.55` | 聚类/主簇拒绝/异簇证据余弦阈值 |
| `VD_PRIMARY_MIN_SHARE` / `VD_PRIMARY_MIN_RATIO` | `0.40` / `1.25` | 主簇置信门槛（不足则全放行） |
| `VD_ANCHOR_MIN_S` | `6.0` | 预览临时锚点一致语音充足时长（去重后新增时长） |
| `VD_EMBED_THREADS` | `2` | 嵌入线程数（与 ASR 并发时用 2） |
| `VD_DENOISE_ATTEN_LIMIT_DB` / `VD_DENOISE_MAX_S` / `VD_DENOISE_SNR_DB` / `VD_DENOISE_THREADS` | `12` / `12` / `10` / `1` | DPDFNet 衰减上限/最长时长/auto SNR/线程 |
| `VD_PREPROCESS_TIMEOUT_S` | `30` | bash 整段/文件预处理子进程超时（秒） |

## 安装

```bash
~/.local/bin/voice-dictate-install.sh            # 默认：pinned clone+构建 + Q5_K_M + VAD v5 + 预处理资产
~/.local/bin/voice-dictate-install.sh --model Q4_K_M   # 额外下载该档（也可 Q8_0）
~/.local/bin/voice-dictate-install.sh --check    # 只读诊断（不改任何文件）
~/.local/bin/voice-dictate-install.sh --force    # 强制重建引擎
```

- 幂等：sha256 匹配跳过下载；clone 已在 pin commit 且 bin 存在跳过构建。
- 下载落临时文件、校验 sha256 通过才 `mv`；`VD_MODELS_DIR=<dir>` 可离线复用已有资产
  （GGUF/ONNX 按本地文件名，含 `silero_vad_v5.onnx`；sherpa tarball 按 tarball 名或已解压
  lib 目录；sha 须匹配 pin）。
- 预处理资产由默认安装补齐：sherpa-onnx v2.0.4 两库 + `campplus_zh.onnx` + `dpdfnet_baseline.onnx`
  + Silero VAD v5 ONNX；`--check`（只读，不改任何文件）会把
  `vad5/onnxrt/sherpa/campplus/dpdfnet` 一并列出（大小/sha 与 pin 对照）。
- 系统依赖（git/cmake/gcc 或 c++/curl/sha256sum，ninja 可选，tar/bzip2）**不由脚本安装**（脚本不 sudo）：
  归 eos-bootstrap / `pacman -S git cmake gcc curl coreutils ninja tar bzip2`。缺哪个脚本会明确报错列出。

### 迁移到新机（快速办法）

整目录拷过去即可（模型+源码+构建产物都在里面）：

```bash
rsync -a ~/.local/share/voice-dictate/ <newhost>:~/.local/share/voice-dictate/
ssh <newhost> '~/.local/bin/voice-dictate-install.sh --check'   # 核对
```

ABI/glibc 不同的机器请在新机重跑安装脚本（构建产物不保证可移植）。

## 模型出处表（pin，集中在安装脚本顶部变量）

| 项 | 值 |
|---|---|
| transcribe.cpp repo | https://github.com/handy-computer/transcribe.cpp.git |
| pin commit | fcdf11ce393741db1bf7a84c9d3b6d74c6684866（main，2026-12-07 "Add Cohere Transcribe 2 (cohere_v2), release 0.6.0 (#318)"；工作区 clean） |
| 构建方式 | `cmake -B build -DCMAKE_BUILD_TYPE=Release -G Ninja` + `cmake --build build`（本机 CMakeCache：Ninja/Release，`build/build.ninja` 存在，bin/transcribe-cli 在位；README 构建命令同上，无 GPU 选项即纯 CPU） |
| HF 发布方 | handy-computer（GGUF 预构建）；上游检查点 CohereLabs/cohere-transcribe-2.0-nano @ f99c59783033a47d6258fc658ed64b6e5be9c2de |
| Q5_K_M（默认） | https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/main/cohere-transcribe-2.0-nano-Q5_K_M.gguf · 385788960 B · sha256 b4777c482d026ef4f9b9df26692e41abf0a214cf4324ebbee86756e97c16286f |
| Q4_K_M（可选） | …/cohere-transcribe-2.0-nano-Q4_K_M.gguf · 334728224 B · sha256 96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81 |
| Q8_0（可选） | …/cohere-transcribe-2.0-nano-Q8_0.gguf · 527797280 B · sha256 2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89 |
| Silero VAD v5 ONNX（MIT） | https://github.com/snakers4/silero-vad/raw/refs/tags/v5.0/files/silero_vad.onnx · 2313101 B · sha256 6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396 |
| sherpa-onnx v2.0.4 (Linux x64 shared-no-tts) | https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-linux-x64-shared-no-tts.tar.bz2 · 41877951 B · sha256 cfcec5d93bf52bd3d4653fe766a6cf6018ca2986563a4245617b9353c1eb1327（仅安装 lib/libonnxruntime.so 27026609 B / 4b3607aebd1784b26b6f9b20e4bd974c7ab8287043e4d095cb7d2cb40b5e566e 与 lib/libsherpa-onnx-c-api.so 7299880 B / a01f09f095921f3c920d4ab9034d91a8517970741eac6e818fbb8385ce921a3f；Apache-2.0） |
| campplus_zh.onnx | https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx · 28281139 B · sha256 e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25（3D-Speaker CAM++ zh-cn，192 维） |
| dpdfnet_baseline.onnx | https://github.com/k2-fsa/sherpa-onnx/releases/download/speech-enhancement-models/dpdfnet_baseline.onnx · 8791035 B · sha256 debaf0e8893479fca91b8b4c1eae8db195aa8980ccc9012f5809fde2b738151a（DPDFNet baseline 16k，attenuation_limit_db=12） |

> 出处来源：transcribe.cpp 内 `docs/models/cohere-v2.md`、`docs/models/cohere-transcribe-2.0-nano.md`
> 的下载表与 pin 段；Silero VAD v5 ONNX 来自 snakers4/silero-vad v5.0 发布（MIT）；预处理资产来自 sherpa-onnx v2.0.4 发布包与
> speech-enhancement-models / speaker-recongition-models release；模型与库 sha256/大小为装机脚本 pin 的本机实测。
> pin 升级须先更新本机实测值再改脚本，禁止猜 URL/commit。

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `VD_BASE` | `~/.local/share/voice-dictate` | 安装脚本的基目录；voice-dictate 内部 BASE 固定同路径（BIN/MODEL 可单独覆盖） |
| `VD_BIN` | `$BASE/transcribe.cpp/build/bin/transcribe-cli` | transcribe-cli 路径 |
| `VD_MODEL` | `$BASE/models/cohere-transcribe-2.0-nano-Q5_K_M.gguf` | 默认模型（Q4_K_M/Q8_0 需自设） |
| `VD_VAD_MODEL` | `$BASE/models/silero_vad_v5.onnx` | Silero VAD v5 ONNX（唯一真源）；缺失自动降级，不阻断 |
| `VD_VAD_THRESHOLD` / `VD_VAD_MIN_SILENCE_S` / `VD_VAD_MIN_SPEECH_S` / `VD_VAD_MAX_SPEECH_S` / `VD_VAD_TIMEOUT_S` | `0.5` / `0.15` / `0.25` / `20.0` / `2.0` | VAD 参数与 RPC 超时（bash 透传给 helper/worker/`--vad-only`）；细节见「VAD 单一真源」 |
| `VD_RPC_PING_TIMEOUT_S` / `VD_RPC_VAD_TIMEOUT_S` / `VD_RPC_CHUNK_TIMEOUT_S` / `VD_RPC_PREVIEW_TIMEOUT_S` / `VD_RPC_FINALIZE_TIMEOUT_S` | `1.0` / （回退 `VD_VAD_TIMEOUT_S`）/ `5.0` / `5.0` / `30.0` | worker RPC 超时覆盖 |
| `VD_PREPROCESS` | `1` | 会话预处理总开关（0=关闭透传基线）；详见「会话预处理」 |
| `VD_SHARPA_LIB_DIR` / `VD_EMBED_MODEL` / `VD_DENOISE_MODEL` | `$BASE/sherpa/lib` / `$BASE/models/campplus_zh.onnx` / `$BASE/models/dpdfnet_baseline.onnx` | 预处理库与模型路径 |
| `VD_PREPROCESS_DENOISE` | `auto` | auto 高噪才启用 DPDFNet；0/1 强关/强开（仍受预算/时长限制） |
| `VD_PREPROCESS_BUDGET_S` | `2.0` | 单块预处理预算（秒），超限原样透传 |
| `VD_MODELS_DIR` | （空） | 安装脚本离线复用目录（仿 OCR_WHEELS_DIR；含 tarball/已解压 lib 目录） |
| `VD_MISSING_WARN_TTL` | `604800` | 运行时缺失节流秒数（首次/过期写 stderr+log、TTL 内重复只写 HUD error 卡；0=每次 stderr；非法值回退默认并告警 stderr） |
| `VD_STATE_DIR` | `~/.local/state/voice-dictate` | 状态/preview/marker 目录（hotkey 的 `hotkey.state`/`hotkey.lock` 同目录） |
| `VD_HOLD_MS` | `300` | 快切键点按/按住分界（ms）：press→release 小于此值算点按切换，大于等于此值算按住说话；hotkey 脚本读取，仅校验正整数（无上下钳制），非法/非正回退默认 300 |
| `VOICE_DICTATE_BIN` | （空） | hotkey 调用 voice-dictate 的可选覆盖路径（测试/隔离 stub 用）；未设时按序解析：同目录 `voice-dictate` → 同目录仓库源名 `executable_voice-dictate` → PATH 的 `voice-dictate` |

其余运行变量（VD_LANG/VD_STYLE/VD_THREADS/VD_CHUNKED_FINAL/VD_LLM 等）见脚本头注释。

## 验证

离线门禁（合成 HOME/缺资产环境，不碰 live 状态；真实模型需显式打开）：

```bash
node scripts/verify.mjs                                              # 全量门禁（离线默认跑满 8 步）
node scripts/verify.mjs --only voice-dictate-vad                   # 单步：VAD 门禁
node scripts/verify.mjs --only voice-dictate-worker                # 单步：worker 门禁
node scripts/verify.mjs --only voice-dictate-acceptance            # 单步：最终验收门禁
scripts/tests/verify-voice-dictate-vad.sh                            # VAD：512 契约/golden IoU/CLI 契约
scripts/tests/verify-voice-dictate-worker.sh                         # worker：帧协议/并发/超时/故障/隔离静态
scripts/tests/verify-voice-dictate-acceptance.sh                     # 验收：helper 隔离/故障降级/首帧延迟/预算
scripts/tests/verify-voice-dictate-speaker.sh                        # 说话人预处理回归
scripts/tests/verify-voice-dictate-waveform.sh                       # HUD/levels/collector 回归
scripts/tests/verify-voice-dictate-hotkey.sh                         # 快切键：点按/按住/自动重复/锁/幂等 + listen 桥接与 i3 Caps/Scroll_Lock 静态断言
node scripts/tests/lint-abs-paths.mjs                                # 绝对路径 lint
```

干净离线复验（unset 真实资产/真实开关后跑全量，防误吃 live 资产）：

```bash
env -u VD_TEST_PREPROCESS_REAL -u VD_VAD_MODEL -u VD_SHERPA_LIB_DIR \
    -u VD_SHARPA_LIB_DIR -u VD_EMBED_MODEL -u VD_DENOISE_MODEL \
    -u VD_TEST_FIXTURES_DIR node scripts/verify.mjs   # PASS 8/8（~46s）
```

真实模型门（资产缺失自动 skip、不失败）：`VD_TEST_PREPROCESS_REAL=1` 并把资产指到
`~/.local/share/voice-dictate/`（`VD_VAD_MODEL`、`VD_SHERPA_LIB_DIR`/`VD_SHARPA_LIB_DIR`、
`VD_EMBED_MODEL`、`VD_DENOISE_MODEL`），夹具用 `VD_TEST_FIXTURES_DIR` 或逐个
`VD_TEST_FIXTURE_<NAME>` 定位（`scripts/tests/golden/voice-dictate-vad-baseline.json`
冻结了基线 sha256/segs 与各夹具的 env 名）。

- `verify-voice-dictate-vad.sh`：配置默认值、512 喂入契约（长度/零填充尾窗/Flush/单喂入点静态门禁）、
  缺资产降级、`--vad-only` 离线失败形状（rc≠0 且 stdout 空）、真实模式下对 golden 基线的 IoU。
- `verify-voice-dictate-worker.sh`：帧协议单测（拆分/粘包/大包/零 payload/截断/坏 JSON）、
  fake worker 并发解复用、超时迟到回复自同步、SIGKILL pending 快速失败不留僵尸、
  spawn 失败安全、生产 `--worker` EOF 干净退出；静态断言 helper/bash/worker 无旧 VAD 调用
  与无双轨开关。真实模式下测 ping/VAD 延迟、并发双 lane、RSS。
- `verify-voice-dictate-acceptance.sh`（harness 注册名 `voice-dictate-acceptance`，env 门控、
  离线干净 skip）：helper/worker maps 隔离、worker SIGKILL 后降级、缺 VAD/缺 lib 降级、
  首帧延迟、终稿预处理预算、bash dry 契约与基线保持。
- `verify-voice-dictate-speaker.sh`：默认离线覆盖语法/API、`VD_PREPROCESS=0`/缺 lib/模型等长透传、
  8k WAV 禁用透传、锚点阈值/重叠纯函数、helper/bash 接线与 install `--check` 只读；
  `VD_TEST_PREPROCESS_REAL=1` + `VD_TEST_FIXTURE_WAV`/`MIXED2` 时跑真实模型且不再 skip：
  `real_pp_equal_length` / `real_bash_dry_clean` / `tmp_cleaned` / `real_preview_overlap_dedup`
  （混合夹具静音/保留/等长/转录对比等）。
- `verify-voice-dictate.sh`：静态/安装 precheck/MISSING TTL/install `--check`。
- `verify-voice-dictate-hotkey.sh`（harness 注册名见 `harness.config.json`，直接执行
  `bash scripts/tests/verify-voice-dictate-hotkey.sh`）：隔离 stub（假
  `VOICE_DICTATE_BIN` + 独立 `VD_STATE_DIR`）覆盖点按切换、按住说话、长按自动重复
  只更新状态不重复触发、处理中锁（`start`/`stop` 被拒/忽略）、失败与重复调用幂等；
  另以 PATH 上的 fake `keyd`（`KEYD_BIN`）验证 listen 桥接（短按只 start、
  长按 start+stop、其他层/布局行不触发，无需真实 keyd），并静态断言 i3 的
  `voice-dictate-hotkey listen` 自启与 `Scroll_Lock` cancel 绑定（旧的组合键绑定
  已不存在）；Xvfb/i3 集成段验证 Scroll_Lock 触发 cancel（无 Xvfb/i3/xdotool 则 skip）。

### 验收数据（v2 最终复验）

以下为最终复验在冻结夹具/生产路径测得的数值（本机纯 CPU）：离线全量 8/8 PASS（~46s），
真实模式 vad/speaker/waveform/worker/acceptance 均通过。

Gate 1 VAD（v5 默认参数；核心夹具门槛 IoU≥0.90、复杂≥0.70）对冻结基线的 IoU
（16kHz，样本级区间；`b_only` 在默认参数下为 ~0.945，并非更高）：

| 夹具 | IoU |
|---|---|
| mixed2 | 0.9629 |
| slice30s | 0.9828 |
| noisy3s | 0.9881 |
| b_only | 0.9453 |
| mixed | 0.8781 |
| pause_0p3 | 0.7533 |
| pause_0p8 | 0.9354 |
| pause_1p5 | 0.9759 |
| speech_at_start | 0.9850 |
| speech_at_end | 0.9840 |
| a_only | 0.9580 |
| long30s | 0.9868 |
| slice10s | 0.9750 |
| short0p5 | 0.9727 |
| short0p3 | 0.9313（已检出，5120 样本） |
| silence3 / whitenoise3 / tone440_3 | 均 0 段（IoU 1.0） |

短停顿（0.3s）IoU 偏低主要因 `min_silence=0.15s` 会把短停顿当段界切开；纯静音/白噪/纯音均不误报。

Gate 2 worker 延迟与资源：

| 指标 | 最终实测 | 目标 |
|---|---|---|
| ping（×200） | p50 0.097ms / p95 0.325ms | p95 ≤1ms |
| VAD 0.5s / 3s / 30s | ~5ms（3–5.6ms）/ ~24ms（13–30ms）/ ~240ms（134–265ms） | — |
| 并发（40 heavy 轮 embed3/preview3/denoise10/embed30 混合 + 65 VAD 轮 @250ms） | 0 错误、无死锁，负载下 VAD p95 ~10–25ms | ≤50ms |
| worker RSS（常驻/正常） | 启动驻留 128.5MB；正常负载 133.1MB；新会话 128.3–129.9MB | ≤250MB |

已知观察（与上行目标分开记）：首次 ping 有 ~0.7s warm-up 离群值（p95 仍通过）；
人工 30s CAM++ 诊断 embed（`embed` 诊断 op，非会话路径）压力下 RSS 高水位 ~279.6–280.8MB
平台——是 sherpa/ORT 原生 arena 不是泄漏（`malloc_trim` 只回收 ~5MB）；会话管线嵌入窗
≤2.5s，helper 正常路径保持 ~133MB。

Gate 2/3 helper 与终稿：

- 隔离：正常会话 helper 的 maps 无 `libsherpa-onnx-c-api`/`libonnxruntime`，
  worker maps 两者皆有；状态 recording+processing，≥189 个 levels 帧，
  `.final-raw` ready=true 且 preprocess ok / matches_chunks=true，无临时 wav，worker 已 reap。
- 故障降级：就绪后 SIGKILL worker → helper rc0、不挂、无孤儿/临时文件，且不写 ready
  `.final-raw`（bash 整段回退成立）；缺 VAD 模型 / 缺 lib 目录 → helper rc0、转写照常完成、
  无临时/孤儿（nolib 时 worker maps 两库皆无，属预期）。
- 首帧延迟（helper spawn→首帧，中位）：`VD_PREPROCESS=1` 98.7ms vs `=0` 99.9ms，
  差值 −1.2ms（目标 ≤50ms，异步 spawn 不吃首帧）。
- 终稿预处理（并发 VAD 下 5 次）：p95 10s=224ms、30s=492ms（目标 ≤2.0s）。
- `VD_PREPROCESS_BUDGET_S=0`：applied=False、等长安全透传；bash dry rc0、stdout 只有
  `raw:/l1:`、`.preprocess-*` 已清理；`VD_PREPROCESS=0` 基线保持。

既有真模型摘要（沿用）：16.65s 混合夹具（A/B/A）输出严格等长（266400 samples）、
clusters=3、muted=5.564s；raw 中旁人两句在 filtered 后消失且目标两句保留；`VD_PREPROCESS=0`、
缺 lib/缺模型、budget=0 均字节透传；`VD_SPEECH_TRIM=1` + helper 终稿 matches_chunks=true、不吞字；
clean 样本下 `VD_PREPROCESS_DENOISE=auto` 不触发。最终复验未复现生产缺陷；无旧双轨开关。

已知差异与限制（v2 口径）：

- ASR 仍是 transcribe.cpp + Cohere GGUF，未迁移到 sherpa ASR；sherpa 只出现在预处理域。
- 无 VoxLock、无持久声纹/多用户档案、无会话内纠错 UI（锁错只能取消重录）。
- 短于 1.5s 的语音保守放行（漏检优先于误删）；`min_silence=0.15s` 会切开短停顿，
  pause_0p3 类夹具 IoU 明显偏低。
- worker 每会话新建、熔断不中途重启（状态不可续跑是设计选择）；下一会话重新 spawn。
- 旧 GGUF VAD 已移除：golden 基线只作 IoU 对照，不再是运行依赖。
- 预览与终稿在边界场景可能短期不一致，终稿以完整会话主簇 + finalize 校验为准。
- Fn 键不可观测：本机 ASUS Fn 由 EC 直接消费、内核输入设备不声明
  `KEY_FN`/`KEY_FN_ESC`，Fn+Esc 为固件 FnLock，OS 收不到事件——取消键无法做成
  Fn+Esc，改走 Caps/keyd（voice 层 Esc→Scroll_Lock，见「快切键」）。

## 告警模型（仅 HUD error 卡 + 节流 stderr/log）

1. **apply 后告警**：`.chezmoiscripts/linux/run_after_warn-voice-dictate-missing.sh.tmpl`
   —— 每次 `chezmoi apply` 检查 VD_BIN 可执行 + VD_MODEL 存在，任一缺失向 stderr 打一行
   含安装命令的告警，恒 exit 0；齐全静默。VAD 不参与判定。
2. **运行时预检**：`voice-dictate` 在开始录音前（拉起 ffmpeg/helper 之前）及
   `file`/`dry` 转写前检查 BIN/MODEL。缺失时不启动录音/转写：
   每次尝试都写 `preview.json` error（复用既有 preview_py 通道，仅 HUD 错误卡，
   不再发桌面通知），驱动 `dictation` 大卡并显示未安装原因与安装命令；
   stderr/logline 按 `VD_MISSING_WARN_TTL` 节流（`$VD_STATE_DIR/asr-missing.marker`
   原子 tmp+mv + mtime 判定，仿 screenshot.sh 的 `_mark_no_venv_warned`）：
   首次/过期写 stderr+logline+marker，TTL 内重复尝试只写 preview 不再打 stderr，
   TTL=0 则每次都打。已装时行为与改造前完全一致。

## 故障排查

| 症状 | 查 |
|---|---|
| 按 `Shift+u` 浮层报 ASR 未安装 | 误触旧键位残留预期：语音入口已改为 Caps（见「快切键」），按 Caps 浮层报 ASR 未安装查 `voice-dictate-install.sh --check` 看缺 bin 还是缺模型；跑安装脚本（错误卡标签「语音识别未安装」；TTL 内重复尝试只更新卡片、不再重复 stderr，属节流正常） |
| 按 Caps 没反应 / Scroll_Lock 取消无效 | 先确认 keyd 已加载 `overload(voice, noop)` + `[voice] esc = scrolllock` 系统配置且 listen 桥接在跑（单实例锁 `$STATE_DIR/hotkey.listen.lock`，重复启动的实例直接退出）；点按（< `VD_HOLD_MS`）保持录音、按住松开才停转写，`VD_HOLD_MS` 过大时按住无反应先查该值，再看 `$VD_STATE_DIR/hotkey.state` 是否异常残留（正常松开层会收尾、`cancel` 会按是否仍按住删除或改写为 `down=1`/`action=ignored`，见「快切键」）；CapsLock 不再切换大小写属有意丢弃，非故障 |
| 录完才报「转写失败」 | `~/.local/state/voice-dictate/log.txt`、`--check` 核 sha 是否被改；重跑安装（mismatch 不覆盖、报错中止） |
| sha256 mismatch | 文件损坏/被替换；删该文件后重跑安装脚本（脚本拒装 mismatch 文件） |
| VAD 不可用但能转写 | 正常降级；`--check` 确认 `vad5` 行，缺失跑安装脚本补齐；静音门控此时走更严峰值支路（见 `.vad.err`） |
| 换了 VD_MODEL 仍报旧路径 | 预检用当前环境 VD_BIN/VD_MODEL；apply 告警同理（勿混 HOME 的默认）；VAD 路径同理走 `VD_VAD_MODEL`（默认 `silero_vad_v5.onnx`），与 ASR 的 `VD_BIN` 无关 |
| 构建失败 | 缺工具链提示看安装脚本报错；系统包走 eos-bootstrap/pacman，本脚本不 sudo |
| 声波正常但疑似 VAD 出问题 | 看 helper stderr 是否有 `level vad broken`：worker 死亡/缺模型立即熔断、普通错误连败 ≥3 次熔断后回退纯能量门控（声波照常、不关门），worker 正常空结果不算失败；熔断后本会话不重连，修好资产后重新开始一次听写 |
| 胶囊不显示（只有终态卡片或都无） | 看 `$VD_STATE_DIR/preview.json` 的 `state`：active（`starting`/`recording`/`processing`）与 quiet 终态（`done`/`copied`/`empty`）才开 `dictation-pill`，仅 `error` 开大卡，终态须 `now < visible_until`（done 约 1s 很短，易错过）；再查 ewwstate daemon 是否在跑、collector 是否报错（`journalctl --user -u ewwstate` 或对应日志），以及目标窗口几何是否迟迟解析不到（collector 会延迟开窗而非开错屏） |
| 波形不动 / 全是地板 | 录音中看 `$VD_STATE_DIR/levels.json` 是否存在且 `ts` 在持续刷新、`bars` 是否 >0：不存在先查helper 是否带 `VD_LEVELS=0`（关则恒地板，属预期）；`ts` 停滞/过期多为 helper 电平线程写失败，看 helper stderr 是否只记过一次 `levels write failed`；`session` 与 `preview.json` 不一致、`levels.json` 已过期（>0.5s）、或 `bars` 为空/超 64 都会被 collector 降级全地板（`VD_LEVEL_BARS` 改到 4..32 仍在归一化范围内，不会整段降级） |
| levels.json 缺失或过期（>0.5s） | 确认录音确实在进行（电平线程随 helper 起停，结束后文件会停在旧 `ts`，属正常）：录音中仍缺失/停滞则查 `$VD_STATE_DIR` 可写性与 helper 日志；本机时钟跳变会让 `ts` 与 collector 的 `now` 差 >0.5s 而整段降级，校时后重启一次听写 |
| `VD_LEVELS=0` 排查 | 关电平只影响声波（不起线程、不写 `levels.json`），转写/卡片不受影响；临时关时静态检查/离线测试可用 `VD_LEVELS=0`，要恢复声波去掉该变量或设 `1` 后重新开始一次听写（运行中改环境变量不生效） |
| 安静时声波仍波动 | 先确认门控开（`VD_LEVEL_GATE` 未设 0）：查 `levels.json` 的 `speech` 是否恒 false 却 bars>0（门控关闭的旧裸电平）；门控开仍波动多为底噪刚好顶穿 `floor+OPEN_DB`/`ABS_DBFS`：抬 `VD_LEVEL_OPEN_DB` 或 `VD_LEVEL_ABS_DBFS`、拉长 `VD_LEVEL_CALIB_MS`（上限 2000，攒够稳态底噪样本）；风扇等稳态噪声若在校准期就在场，floor 会学到它则不波动 |
| 说话没声波 / 声波迟迟不出 | 多为门控关太紧：降 `VD_LEVEL_OPEN_DB`/`VD_LEVEL_ABS_DBFS`、缩短 `VD_LEVEL_CALIB_MS`；VAD 开时再降 `VD_LEVEL_VAD_THRESHOLD` 或拉长 `VD_LEVEL_ONSET_GRACE_MS`（上限 1200），先用 `VD_LEVEL_VAD=0` 分流是能量门控还是 VAD 确认在拦；纯音/大嗓门噪声不出波属预期（VAD 判非语音）。若只有句中闪断（短暂不出波又恢复），多为校准 floor 被污染顶高：VAD 生效时上限已降至 −45 缓解，再不行先延 `VD_LEVEL_CALIB_MS` |
| ``| processing 没有声波只有三点 | 正常：`processing` 不消费 levels，声波槽换三点 spinner 且不滚 live_tail；若一直停在 processing 不转终态，查转写本身（`log.txt`/final 回退），与波形无关 |
| 成功后弹大卡 / 无 copied 提示 | 查版本是否仍旧路由：新行为 done 只在胶囊显示静态圆点+「已上屏」1s，不弹大卡；焦点飘移/粘贴失败/`VD_NO_PASTE`/文件模式走 `copied`（4s「已复制，按 Ctrl+V」）仍在胶囊；只有 error 才弹大卡。若仍见成功大卡，多为 collector 未更新/daemon 未重启 |
| 频谱柱都差不多高（像旧历史波） | 先确认模式：`VD_LEVEL_BARS_MODE` 未设 history 且 `VD_LEVEL_GATE` 未设 0（gate 关时 bars 为旧环）；频谱下稳态音各柱接近多为 per-band floor 已追平或 SPAN 太大：减小 `VD_LEVEL_BAND_SPAN_DB`、确认输入不是宽带白噪 |
| 某频段全空 / 高频段不出 | per-band floor 只在 speech 帧更新且初值 −65：该带能量低于 floor 时恒 0；降 `VD_LEVEL_BAND_FLOOR_HI` 或抬 `VD_LEVEL_BAND_SPAN_DB` 无效于此（先降 floor 上限/下限），或放宽 `VD_LEVEL_BAND_MAXHZ` 让目标频段落入带内；坏带宽（MIN≥MAX/超范围）会整体回退默认 100/6000 而非沿用坏值；实在异常可回退 `VD_LEVEL_BARS_MODE=history` 对照 |
| 频谱闪烁 | 抬大 `VD_LEVEL_BAND_REL`（衰减慢）减小 `VD_LEVEL_BAND_SPAN_DB` 反而更闪先别动；调低 `VD_LEVEL_BAND_FLOOR_HI` 稳住底噪；仍闪可回退 history 模式（旧环纯 RMS 天然平滑） |
| 预处理没生效 / 仍转写原始音频 | `voice-dictate-install.sh --check` 看 `vad5/onnxrt/sherpa/campplus/dpdfnet` 是否 OK；确认 `VD_PREPROCESS` 非 0 且 `VD_SHARPA_LIB_DIR`/`VD_EMBED_MODEL`/`VD_VAD_MODEL` 存在；看 `$VD_STATE_DIR/.session.log`（worker stderr 转记，含 readiness/熔断行，`VD_DEBUG=1` 更细）与 `.preprocess.err`；缺任一默认透传不阻断转写，属预期降级。worker 已熔断时本会话不再重试，下一会话重新 spawn |
| 录完报转写失败但整段其实可用 / 进了 empty | 先分流：`log.txt` 里 `finalize source=` 看是否走了整段回退；静音走 empty 看 `empty reason=silence-gate` 的 `vad=` 诊断（`none`+峰值极小 vs `unavailable` 更严支路），`.vad.err` 有 details；再查 `preprocess finalize rejected`（曾 ready 后死亡/校验拒绝 → 整段回退，属正确降级不应吞字） |
| 旁人说话仍进文字 | 方案 A 只在主簇置信（share>=0.40 且 ratio>=1.25）时压非主簇：旁人说得更多/更响/先开口可能锁错；短插话 <1.5s、重叠说话、音色相近会放行；无会话内纠错入口，取消重录；可看日志 `primary_*`/`cluster_details` 与 `preprocess` meta |
| 预览与终稿不一致 / 预览把目标静音 | 预览用独立临时锚点（默认需 6s 去重后新增一致语音），可能锚错；终稿用全会话主簇重算并覆盖。查 helper 日志 `anchor` 与 `muted_*`/`overlap_s`；如预览异常取消重录 |
| 降噪没触发或音质变差 | `VD_PREPROCESS_DENOISE=auto` 仅在非语音>=0.5s、SNR<10dB、音频<=12s 时启用；clean/低噪不触发属设计；必要时可 `=1` 强制（仍受 `VD_DENOISE_MAX_S`/预算限制）；GTCRN 已弃用（实测可能改字），勿换回 |
| 预处理后仍超时/延迟高 | `VD_PREPROCESS_BUDGET_S` 默认 2.0s，超限整块原样透传（`preprocess.error=budget-exceeded`）；worker RPC 超时另见 `VD_RPC_*`/`VD_PREPROCESS_*_TIMEOUT_S` 表；DPDFNet 30s≈3.47s，auto 因此限 <=12s；`VD_EMBED_THREADS=2`（实测线程越多反而慢）；双 lane 并发下 heavy 变慢 30–80% 属已知（VAD lane 不受影响） |
