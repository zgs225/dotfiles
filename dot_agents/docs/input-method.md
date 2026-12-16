# Input Method — fcitx5 + Rime/万象

这套输入法的**框架层**（fcitx5、immodule、XIM/Qt/GTK 环境变量）几乎不会坏；坏的是
**跑在 fcitx5 进程里的 Rime 引擎**，而且坏得毫无提示：`fcitx5-remote` 照样报
"IM=rime / state=2"，敲 `nihao` 却既没有预编辑也没有候选窗，字母原样漏给应用。
2026-12-11 就是这种"静默假死"——重启 fcitx5 立刻好，但当时 `-d` 起来的进程把所有
日志丢进 `/dev/null`，病因无法回溯。

本文记录：把"能不能打中文"从一个**感觉**变成一个**可探测的量**，以及探测到之后
怎么自愈。核心是 fcitx5-rime 把引擎状态暴露在 DBus 上（`/rime` 对象的
`org.fcitx.Fcitx.Rime1`），所以不需要模拟键盘，就能问引擎"你还活着吗、方案还在吗"。

## 一句话架构

```
i3 exec ──(兜底 systemctl --user start)──┐
                                          ▼
                         fcitx5.service  (systemd user, Restart=always, --replace)
                                 │  -D --verbose default=4 --disable=pinyin,cloudpinyin,wayland
                                 │  日志 → journald (journalctl --user -u fcitx5)
                                 │
                                 ├── DBus /rime  org.fcitx.Fcitx.Rime1
                                 │      GetCurrentSchema / IsAsciiMode / ListAllSchemas
                                 │      SetAsciiMode / SetSchema
                                 │
            ime-watch.timer (60 s) ─┴─→ ime-watch.sh  探测→判定→自愈（restart）
                                              │ 写 ~/.local/state/ime-watch/{state,events.log,...}
                                              ▼
                                  通知只在异常/自愈失败时发（dunst），恢复静默

  $mod+Shift+i     ──→ ime-fix          （轻量：不惊动客户端）
  $mod+Shift+Ctrl+i──→ ime-fix --hard   （强重启 fcitx5）
  （两个脚本都在 ~/.local/bin，该目录**不在 PATH**，调用请用全路径）
```

## 组件

| 路径 | 角色 | 归属 |
|---|---|---|
| `~/.config/systemd/user/fcitx5.service` | 唯一的 fcitx5 启动点（启动参数、日志、崩溃自动拉起、`--replace`） | chezmoi |
| `~/.config/systemd/user/ime-watch.service` + `.timer` | 60 s 巡检（oneshot + timer） | chezmoi |
| `~/.local/bin/ime-watch.sh` | 探测/判定/自愈本体 | chezmoi |
| `~/.local/bin/ime-fix` | 人工急救（分级升级） | chezmoi |
| `~/.config/i3/config` | 只保留兜底 `systemctl --user start fcitx5.service` + 两个急救键 | chezmoi |
| `~/.local/share/fcitx5/rime/` | 万象方案、`build/*.bin`、`*.userdb` | 部分 chezmoi（`wanxiang.custom.yaml`） |
| `~/.local/bin/rime-backup` + `rime-backup.timer` | 词库备份（与本功能正交，仍独立） | 本地脚本 |

## 状态契约

`~/.local/state/ime-watch/` 下四个文件，全部是**纯文本、可 cat**：

| 文件 | 内容 |
|---|---|
| `state` | `ok` / `broken` / `down` / `hung` / `no-schema`（跃变即写，供下次比对） |
| `consecutive-failures` | 连续异常计数；`ok` 立即归零。**≥2 才动手** |
| `last-heal` | 上次自愈的 epoch 秒；`HEAL_BACKOFF`（默认 600 s）内不再动手 |
| `events.log` | 追加式事件流水（`state:` / `heal:` / `deploy:` / `proactive:`） |

判定（`probe()` 返回 `state|why`）：

| 探测 | 判定 | 动作 |
|---|---|---|
| `pgrep -x fcitx5` 为空 | `down` | `systemctl --user restart fcitx5` |
| `/rime` 三个调用全部超时/报错 | `hung`（引擎卡死或 rime 插件没加载） | 同上 |
| `ListAllSchemas` 为空 | `no-schema`（真正的部署失败） | `touch wanxiang.custom.yaml` + `fcitx5-remote -r`，复查仍空 → 重启 |
| `fcitx5-remote -n` == `rime` 但 `GetCurrentSchema` 为空 | `no-schema`（引擎半死） | 同上 |
| 其余 | `ok` | 若锁屏且已跑满 `IME_MAX_AGE_RESTART`（6 h）→ 静默重启一次 |

重启后一律 `fcitx5-remote -o` + `-s rime` 把状态拉回中文，避免"修好了但停在英文直通态"。

可调环境变量（在 `ime-watch.service` 里加 `Environment=`）：
`IME_WATCH_DRY_RUN`（只报告不动作）、`IME_MAX_AGE_RESTART`、`IME_HEAL_BACKOFF`、
`IME_STATE_DIR`、`RIME_DIR`。

## CLI

`~/.local/bin` 不在 PATH，下面用全路径（想省事就自己加 alias）。

```bash
~/.local/bin/ime-fix                 # 轻量：关 Rime 英文态 → 激活 → 切回 rime → (缺方案则)重部署
~/.local/bin/ime-fix --hard          # 以上不够则强制重启 fcitx5（XIM 老客户端可能需重开应用）
~/.local/bin/ime-watch.sh            # 手动跑一轮巡检（与定时器同一逻辑）
IME_WATCH_DRY_RUN=1 IME_STATE_DIR=/tmp/imwt ~/.local/bin/ime-watch.sh   # 沙箱演练，不碰真实状态

fcitx5-remote -n        # 当前输入法名（rime / keyboard-us）
fcitx5-remote           # 0=关闭 1=未激活(英文直通) 2=激活
systemctl --user restart fcitx5
journalctl --user -u fcitx5 | -u ime-watch
```

## 与既有服务的边界

- **fcitx5 只由 systemd 起**。i3 里那行只剩 `systemctl --user start`（幂等兜底）；
  不要再写 `exec fcitx5 -d`，否则会出现两个实例争 DBus 名字，而且日志又回 `/dev/null`。
- `--disable=pinyin,cloudpinyin,wayland` 三个参数**只能在启动点给**：fcitx5 把 addon
  开关存在 ini 的 HiddenOption 里、自己读不回来。所以启动点收敛到单元文件一处。
- `earlyoom` 已经 `--ignore ...|fcitx5|...`，常驻输入法不会被它杀。
- `rime-backup.timer` 与本功能无关：它拷 `*.userdb`，自愈重启不改词库。

## 验证（可重复执行）

```bash
# 1) 单元与定时器
systemctl --user is-enabled fcitx5.service ime-watch.timer
systemctl --user list-timers ime-watch.timer

# 2) 崩溃自动拉起（2 s 内换 pid，服务仍 active）
kill -9 "$(pgrep -x fcitx5)"; sleep 4; pgrep -a fcitx5; systemctl --user is-active fcitx5

# 3) 判定/自愈演练（沙箱 + DRY-RUN，不影响真实状态）
rm -rf /tmp/imwt
IME_STATE_DIR=/tmp/imwt IME_WATCH_DRY_RUN=1 ~/.local/bin/ime-watch.sh    # → ok
DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/nope \
  IME_STATE_DIR=/tmp/imwt IME_WATCH_DRY_RUN=1 ~/.local/bin/ime-watch.sh  # 第 1 轮：只记录
DBUS_SESSION_BUS_ADDRESS=unix:path=/tmp/nope \
  IME_STATE_DIR=/tmp/imwt IME_WATCH_DRY_RUN=1 ~/.local/bin/ime-watch.sh  # 第 2 轮：DRY-RUN 本应重启

# 4) 端到端（需要一个能收 XIM 的应用；新窗口默认英文直通，先激活）
setsid xterm -T imee2e -e bash -c 'cat > /tmp/ime_e2e.txt' &
sleep 3; xdotool windowactivate --sync "$(xdotool search --name '^imee2e$')"
fcitx5-remote -o; fcitx5-remote -s rime
xdotool type --delay 150 nihao; xdotool key space; xdotool key Return
cat /tmp/ime_e2e.txt        # 期望中文（如「你哈尔」）；若是 nihao 则是假死
```

## 排障

- **按了键但没候选、字母直接进应用**：先 `fcitx5-remote`（`2` 才算激活）→
  `dbus-send ... /rime org.fcitx.Fcitx.Rime1.IsAsciiMode`。万象把中英切换放在引擎内部，
  `IsAsciiMode=true` 时 fcitx5 层看起来一切正常、实际只会出英文（这就是"没法输中文"
  最常见的一类）。`~/.local/bin/ime-fix` 会 `SetAsciiMode(false)`。
- **状态 `1`（未激活）**：`ActiveByDefault=False`，显示层根本没开输入法；`fcitx5-remote -o`。
- **每次登录/重启后是英文直通**：见下节"决策记录"——**这是刻意保留的现状**，不是 bug。
- **重启后 XIM 老客户端（WPS / Java / 部分 Electron）打不了中文**：这类客户端把
  IC 绑死在死掉的那个 fcitx5 实例上（参照 bugzilla 2090467，LibreWolf 需重启浏览器），
  重开应用即可。所以急救默认走"轻量"路径，只有 `--hard` 才重启进程。
- **rime 部署失败且自愈无效**：`journalctl --user -u fcitx5 | grep -iE 'error|fail|lua|deploy|schema'`。
  已知上游坑：初次部署失败不报错（rime-ice#1439），表现为"无候选、无提示"，
  单纯重启 fcitx5 不会触发重部署（配置文件没变）——所以脚本用 `touch custom.yaml` 制造变更。

## 关键事实（踩过的坑，别再踩）

1. **`GetCurrentSchema` 在输入上下文销毁的瞬间会返回空串。** 2026-12-11 15:42:50
   第一版脚本据单轮探测就判定"部署失败"并重启了 fcitx5——纯误杀。所以现在要求
   ①`ListAllSchemas` 非空（引擎确实加载着方案）②连续两轮异常，才允许动手。
2. **`fcitx5-diagnose` 看不出这类故障。** 它检查环境变量、immodule、addon 清单，
   全都"正确"——因为框架确实没问题，坏的是引擎运行时状态。它是"装好没有"的诊断，
   不是"活着没有"的诊断。
3. **`-d` 的代价是零日志。** 换成 `-D` + journald 之后，下次复发的第一手材料才存在。
   `--verbose default=4` 是 info；查 rime 时临时加 `rime=5`（或 `key_trace=5` 看按键）。
4. **DBus 激活会起一个"裸" fcitx5。** `/usr/share/dbus-1/services/org.fcitx.Fcitx5.service`
   的 `Exec=/usr/bin/fcitx5` 不带我们的 `--disable` 参数；任何客户端在 fcitx5 停机瞬间
   碰 DBus 都可能触发它，抢走名字让单元起不来。`ExecStart` 里的 `--replace` 保证
   我们的实例是唯一权威。
5. **不同输入上下文各自记状态**（`ShareInputState=No`）。`fcitx5-remote` 读的是
   **当前聚焦那个**，所以"我这窗口是 rime，新开窗口却是英文"是正常的。
6. **锁屏是天然的零打扰重置点。** 这类漂移只在长驻进程里出现，所以
   "已锁屏 + 跑满 6 h → 静默重启一次"比"每天定时重启"更不容易打断工作。

## 决策记录

### 2026-12-11 · fcitx5 迁到 systemd + DBus 探活自愈

**背景**：fcitx5 连跑两天后出现静默假死（state=2 / IM=rime，但按键不进引擎、
无候选窗），重启即恢复；`-d` 使得这次故障零日志、无法定位。同类病因在上游至少两种
（方案部署失败无提示：rime-ice#1439；万象 lua 处理器报错后处理器链中断：deepin 论坛
`super_tips.lua`），都属于"静默"。

**决定**：
1. 启动点从 i3 `exec fcitx5 -d` 迁到 `fcitx5.service`（`--replace` + `Restart=always`
   + journald），i3 只留幂等兜底。代价：依赖 systemd user 会话（本机已有 20+ 单元在用，
   非新增假设）。
2. 不再试图"修好根因"，而是**把故障变成可观测**：用 `/rime` 的 DBus 接口判定引擎是否
   答话、方案是否加载，60 s 一次；自愈手段就是重启（Rime 状态可从 `build/` 与
   `*.userdb` 无损重建）。
3. **连续两轮异常才动手**（实测有瞬态假阳性），自愈失败退避 10 min 防 churn。
4. **不动 `ActiveByDefault`**：它现在是 `False`，即新窗口默认英文直通。
   改成 `True` 能让"新窗口直接中文"，但代价是终端里敲命令要先 Shift 切英文
   （万象的中英切换在引擎内部）；用户已有配置未改，保持原样。需要时改
   `~/.config/fcitx5/config` 一行即可（chezmoi 受管）。
5. 急救分两级（`ime-fix` / `--hard`），因为重启 fcitx5 会打断 XIM 老客户端。

**未做**（有意）：不模拟键盘做"真按键探针"（要给每个探针造一个可见窗口，60 s 一次
的焦点抢占不值得）；不追求探测"引擎在答话但结果不对"这种更细的故障——那类只能靠
用户按急救键，日志留证后再分析。
