# KeepAwake — 常亮（不锁屏 / 不熄屏 / 不睡眠）

一台 i3 + eww + rofi 的 X11 笔电上，让"电脑别锁、别熄屏、别睡"看起来是一件事，
实际是**四条互不相干的链路**。这个功能把它们收进一个开关，并且只在一条状态文件上做
判断，避免出现"关了常亮但 DPMS 还是 0"这类分叉状态。锁屏期间另有一层**生命周期
quiet/defer**：`locked=1` 时引擎与电源栈停手、把 X 更改延迟到解锁，锁屏期熄屏改由
`esc-blank.py` 独占（见 L2 与「与既有服务的边界」）。

## 一句话架构

```
rofi 菜单 / eww bar / i3 热键 / rofi 应用条目
        │
        ▼
~/.config/eww/scripts/keepawake          (sh 包装 → keepawake.py，CLI + 引擎)
        │  写 $XDG_RUNTIME_DIR/keepawake/state  (原子 + flock，含尾部 locked/lock_pid)
        │  起/停 systemd-inhibit 持有者进程 _hold（到期/低电自毁）
        │  xset s / xset dpms 精确保存与还原（locked=1 时 no-op，解锁经 _lock_exit 落地）
        │  systemctl --user kill --kill-whom=main --signal=USR1（即时通知电源栈）
        ▼
ewwstate collector keepawake.py (1s 纯文件读) → topic `keepawake` → eww deflisten (inotify)
        ▲
        └── idle-lock.sh / dpms-auto.sh 各自读同一份 state（bash 内建，零 fork；locked=1 时 defer）

lock.sh（i3lock 生命周期）
        │  i3lock 后台化后 best-effort `keepawake _lock_enter --pid $$`（timeout 2，失败不影响锁屏）
        │  EXIT trap: stop_esc_blank → _lock_exit --pid $$ → 恢复 dunst
        ▼
esc-blank.py（锁屏期独占熄屏）→ esc_blank_state.LockDisplay 纯状态机 lit/dark
```

## 四条链路（为什么要四个开关）

| 杠杆 | 实际拦的东西 | 实现 | 现状 |
|---|---|---|---|
| L1 空闲锁屏 | `idle-lock.service` 里的 xidlehook 定时器 | `idle-lock.sh` 读 state：`active` 时停掉 xidlehook；`screen=0` 时保留 xidlehook 但把锁命令换成 `true`（允许熄灭、永不锁） | 已生效 |
| L2 熄屏 | X server 自身的 blanking（默认 `s 600`，`prefer blanking: yes`）+ DPMS；锁屏时 xidlehook/idle-lock 不再管辖，熄屏改由 esc-blank 状态机独占 | 引擎 `xset s off` / `xset s reset` / `xset +dpms` / `xset dpms 0 0 0` / `xset dpms force on`；关闭时按 `xset q` 快照**逐项还原**。`locked=1` 时 `apply_display()`/`restore_display()` 直接 no-op（不保存/不删 `display.json`、不执行 xset、不 poke dpms-auto），解锁由 `_lock_exit` 按当前 `active/screen` 完整落地一次。锁屏期：`esc-blank.py` + `esc_blank_state.py` 的 `LockDisplay`（lit/dark）负责 ESC 切换与空闲熄屏 | 已生效 |
| L3 主动挂起 | i3 电源菜单、`systemctl suspend`、`loginctl suspend`、logind idle | `systemd-inhibit --what=sleep:idle:handle-lid-switch --mode=block --who=keepawake`，锁的生命周期 = 持有者进程生命周期（进程死 → fd 关闭 → 自动释放） | 已生效 |
| L4 合盖挂起 | root 服务 `lid-watchdog` 在合盖 10s 后执行挂起 | `systemctl suspend --check-inhibitors=no`：合盖是**物理意图**，软件锁不得否决（2026-12-10 起） | 已生效 |

### 关键事实（踩过的坑，别再踩）

1. **`systemd-inhibit` 的 `block` 锁连 root 的 `systemctl suspend` 也拦得住。**
   默认 `--mode=block` 拿到的是**强锁**（`systemd-inhibit --list` 里 MODE=block），
   logind 检查它时不看调用者是否特权——「非特权进程只能拿 `block-weak`」是错的
   （`block-weak` 必须**显式** `--mode=block-weak` 才有）。实测：keepawake 开着时
   `systemctl suspend` 得到 `Operation denied due to active block inhibitor`。
   后果见 2026-12-10 决策记录：合盖 + 常亮 → `lid-watchdog` 每 11s 被拒一次，
   整机在盖子里全速跑了 3 小时。所以合盖路径改用 `--check-inhibitors=no`，
   常亮锁**不得**否决合盖。
   注意还有**第二道闸门**：logind 把 `*-ignore-inhibit` 系列 polkit 动作设为
   `auth_admin_keep`，连 root 都要认证——只改命令仍会被拒：
   `systemctl: The current polkit policy does not allow root to ignore inhibitors without authentication`。
   配套规则由 eos-bootstrap 部署到
   `/etc/polkit-1/rules.d/50-eos-logind-root-ignore-inhibit.rules`（仅 uid 0 +
   suspend/hibernate 的 ignore-inhibit，poweroff/reboot 不放行）。
2. **X 的 blanking 和 DPMS 是两层。** 谁都不设 `xset s` 时，X 服务器仍按默认 600s 黑屏；
   `xset -dpms` 只关背光断电、不拦黑屏。所以"保持屏幕常亮"两个都要动，且**必须能精确还原**
   ——`xset s on` 不等于还原（它会把超时改成硬编码默认值），因此引擎把 `xset q` 解析成快照
   存 `display.json` 再回放。
3. **`systemctl --user kill` 默认把信号发给整个 cgroup。** 用 `--signal=USR1` 打
   `idle-lock.service` 会把 shell 主进程一起杀掉（journal: `code=killed, status=10/USR1`），
   每次切换烧一个 systemd 重启额度，连切 5 次会撞 `StartLimitBurst` 把 unit 打成 failed。
   **必须 `--kill-whom=main`**（只有主 bash 进程带 `KW_FORCE` trap）。
4. **bash 不会因为 trap 打断 `read -t`。** 它执行完 handler 会继续把剩下的超时等完
   （实测：1.2s/4.2s 两次 trap，`read` 仍等到 10s 截止）。所以两个电源脚本把 udev 等待
   切成 1s 的片段，USR1 延迟从 ≤30s 降到 ≤1s；同时因为"trap 可能让 `read` 返回 1 且没有数据"，
   EOF 分支加了连续失败计数（假 EOF 不会连中三次，真 udevadm 死亡会）。
5. **抑制器泄漏不需要特别处理。** `systemd-inhibit` 的锁是进程持有的 fd，`kill -9` 之后
   内核关 fd 就自动释放。所以持有者崩溃 = 自动解锁，UI 侧靠 `holder_pid` 存活检查
   把状态报成 `active=0`，不会留下"永远常亮"的假象。
6. **锁屏期间引擎必须 quiet，熄屏权独占转移。** 常亮开着时引擎持有者会周期性
   `xset dpms force on`；若 `i3lock` 在场时照常执行，ESC/空闲熄屏会被立刻点回来
   （症状：锁屏后按 ESC 不熄屏、或熄了秒亮）。因此 `locked=1` 时
   `apply_display()`/`restore_display()` 整体 no-op，`idle-lock`/`dpms-auto` 也不碰
   xset/xidlehook，锁屏期唯一的熄屏执行者是 `esc-blank.py`；解锁时 `_lock_exit`
   清 `locked` 后按当前状态补执行一次完整的 apply/restore，避免"锁屏期间改了
   on/off、解锁后 X 状态与 state 不一致"。

## 状态契约

`${XDG_RUNTIME_DIR:-/run/user/$UID}/keepawake/state`（`key=value`，`mkstemp`+`rename`
原子写，0600，`flock` 串行化全部修改）：

```
active=1|0            总开关
gen=<n>              代次；持有者只在 gen 未变时改状态（防止旧持有者覆盖新决定）
preset=full|noscreen|lockonly
deadline=<epoch>|0    0 = 无限期
screen=1|0            1 = 保持屏幕常亮（关掉 X blanking + DPMS off）
sleep=1|0             1 = 阻止主动挂起
lid=1|0               历史轴：1 = 请求合盖也不挂起。**已无效**（lid-watchdog 强制挂起，不查锁），
                      保留只为兼容 preset 结构与旧状态文件
holder_pid=<pid>|0
since=<epoch>
reason=<cli|expire|battery|lost>
locked=1|0            内部字段（尾部追加）：1 = i3lock 在场、显示链路 defer
lock_pid=<pid>|0       内部字段：写 `locked=1` 的 lock.sh 进程 pid；防旧锁释放新锁
```

`locked`/`lock_pid` 契约细节：

- **位置与默认**：append 到 state 末尾（`KEYS`/`INT_KEYS`/`DEFAULT_STATE` 均含，
  `keepawake.py:112-115,191`）；旧状态文件缺字段时默认 `0`（`read_state` 以
  `DEFAULT_STATE` 兜底），不 bump `gen`、不重启持有者。`activate`/`do_off`/`set`/
  `extend` 写状态时均原样保留这两个字段。
- **可见性**：**不**进入 `status --json`、也不进 eww topic（`build_payload` 只组装
  既有字段，`keepawake.py:400-408`）；但人读 `status` 会输出（按 `KEYS` 顺序打印，
  `keepawake.py:960-963`）。它们只供同一状态文件的本机读者
  （`idle-lock`/`dpms-auto`/`esc-blank`）做 quiet/defer 判断。

preset → 轴：`full` = screen 1 / sleep 1 / lid 1；`noscreen` = 0 / 1 / 1；
`lockonly` = 0 / 0 / 0。只要 `active=1` 就**一定不锁屏**，`lockonly` 只是额外放行熄屏与睡眠。

同目录还有：`holder.pid`（给 shell 读的镜像）、`display.json`（`xset q` 快照）、
`lock`（flock 目标）。

## CLI

```bash
K=~/.config/eww/scripts/keepawake
$K status                 # 人读
$K status --json          # == eww 的 topic（单行、全部字符串值）
$K on [--preset full|noscreen|lockonly]
$K off | toggle
$K for 30m | 1h | 1h30m   # 定时（隐含开启，保留当前轴）
$K extend 15m             # 无限期时是 no-op
$K set screen=0,sleep=1   # 立即改单轴（会重启持有者、必要时还原/接管 X；locked=1 时只写 state、X 延迟到解锁）
$K _lock_enter --pid PID  # 内部：i3lock 在场（lock.sh 调用）。只写 locked/lock_pid + poke_services，不执行 xset；幂等；被其他存活 pid 持有时拒绝
$K _lock_exit --pid PID   # 内部：i3lock 退出（lock.sh 调用）。清 locked/lock_pid 后按当前 active/screen 完整 apply_display 或 restore_display，再 poke_services；防止旧锁释放新锁
```

`_lock_enter` / `_lock_exit` 实现见 `keepawake.py:902-939`：

- `_lock_enter`：同 pid 重入直接返回 `0`；若 `locked=1` 且现有 `lock_pid` 存活且
  不同 pid，拒绝（返回 `1`）——stale（已死）pid 允许被新锁接管。**不 bump gen、
  不重启持有者、不碰 xset**。
- `_lock_exit`：`locked!=1` 时 no-op 返回 `0`；现有 `lock_pid` 存活且与调用 pid
  不同则拒绝（防止旧锁的迟到 exit 清掉新锁）——`lock_pid` 已死时允许清理自身。
  清字段后立刻按当前 `active==1 && screen==1` 决定完整 `apply_display()`、否则
  `restore_display()`，最后 `poke_services()`（USR1 让电源栈按新策略重评）。
- 两条命令都经 `main()` 的 flock + `reconcile()` 路径（`keepawake.py:973-974,1007-1014`），
  与其他 mutator 串行化一致；调用方（lock.sh）用 `timeout 2` best-effort 包裹，
  失败不得影响锁屏本身。

测试/调试用的环境变量（全部可覆盖，verifier 就靠它们在不碰真会话的情况下跑全路径）：
`KEEPAWAKE_DIR`、`KEEPAWAKE_AC_PATH`、`KEEPAWAKE_BAT_PATH`、`KEEPAWAKE_BAT_MIN`、
`KEEPAWAKE_WARN_SEC`、`KEEPAWAKE_XSET`、`KEEPAWAKE_NOTIFY`、`KEEPAWAKE_EWW`、
`KEEPAWAKE_SYSTEMCTL`、`KEEPAWAKE_NO_INHIBIT`、`KEEPAWAKE_NO_NOTIFY`、
`KEEPAWAKE_NO_EWW`、`KEEPAWAKE_ICON_ON/_TIMED/_OFF`。

## UI 入口

| 入口 | 行为 |
|---|---|
| eww bar 图标（常驻，在"更新"和"控制中心"之间） | 左键 = 开关；右键 = rofi 菜单 |
| 图标本身 | 三态字形，**没有任何文字**：关 = `󰒲`（power_sleep）· 无限期 = `󰅶`（实心杯）· 定时 = `󰛊`（空心杯）。颜色与电池/网络一致（`$fg-secondary`），无高亮底色 |
| 倒计时 | **不在 bar 上**。打开 rofi 菜单（右键图标 / `$mod+Shift+p`）看状态行：`当前：… · 剩余 29:37 · 合盖仍会挂起` |
| `$mod+Shift+p` | rofi 菜单（预设 / 时长 / 演示模式 / +15 分钟 / 关闭） |
| rofi 应用条目（`$mod+space` 里搜「常亮」/`keepawake`） | `keepawake.desktop` → `toggle-keepawake.sh menu`，和热键打开**同一个**菜单。**没有** launcher 前缀方式（`launcher.d/keepawake.sh` 已删除） |

bar 走 `deflisten`（inotify），空闲时零轮询、零子进程；只有值变化才推新行。

**topic 里没有倒计时字段**（`remaining`/`until` 只存在于 `keepawake status --json`，
给 rofi 用）。因为 bar 现在纯图标，如果把秒级倒计时放进 topic，就会每秒重写一次
文件、每秒唤醒 `deflisten` 一次，纯粹为了喂一个已经不存在的 label。加 bar 文案前
先想清楚这一点。

### 字形为什么不是"半杯"

`SymbolsNerdFont-Regular.ttf` 里没有半杯/半满的咖啡字形（MDI 只有 `coffee` F0176 与
`coffee_outline` F06CA）。所以:实心杯 = 无限期，**同一只杯子的空心版** = 有限期，
在 24px 下区分度足够且不引入第二个语义（杯子 = 常亮这件事不变）。码位已对照字体
`cmap` 与渲染图核对，不是猜的。

## 到期 / 兜底

- **到期前提醒**：`KEEPAWAKE_WARN_SEC`（默认 60s，`0` 关闭）。持有者在剩余时间跨过
  提前量的那一刻发一条 `-u normal -t 8000 -a keepawake -i alarm-clock` 通知：
  `常亮将在 1 分钟后结束` + `不锁屏 · … · 截止 15:31` + `按 $mod+Shift+p 可延长（+15 分钟）`。
  每个持有者只发一次；**保持短会话不提醒**（`for 40s` 在 60s 提前量内 → 一开始就不 arm），
  这一条同时天然挡住了“`set`/`extend` 重启持有者导致同一次 deadline 重复提醒”。
  `extend` 会重启持有者 → 对新 deadline 重新计一次，这是预期的。
  注意：提前量在**拉起持有者的那一刻**从环境读取，平时靠代码常量（60），
  `KEEPAWAKE_WARN_SEC` 主要是给测试/一次性 CLI 调用用的。
- 到期：持有者循环（1s tick）发现 `now >= deadline` → 自己执行关闭（写 state、
  还原 X、通知"常亮已到期，恢复自动锁屏/睡眠"）→ 进程退出 → 锁随之释放。
- 低电：只在 `sleep=1` 时检查，每 15s 一次；AC 未被读到 `0` 或电池 `Charging/Full`
  都不动作（绝不猜）。低于 `KEEPAWAKE_BAT_MIN`（默认 15%）→ `reason=battery` + critical 通知。
- 状态自愈：任一 CLI 命令先 reconcile——`active=1` 但 `holder_pid` 已死 → 按 `reason=lost`
  关闭，避免"文件说开着、实际没锁"。另：`locked=1` 但 `lock_pid<=0` 或已死 →
  清 `locked/lock_pid` 并 `poke_services()`（**不** force on；若屏幕实际仍锁着，
  下一次 `_lock_enter` 会重申；holder 丢失的后续处理照常，见 `keepawake.py:591-601`）。
- **锁屏期间（`locked=1`）的延迟落地**：`apply_display()`/`restore_display()` 直接
  **no-op**（`keepawake.py:444-461`）——不保存/不删除 `display.json`、不执行任何 xset、
  不 `poke dpms-auto`。`activate`/`for`/`set`/`off`/到期/低电/`lost` 在锁屏期间**只**更新
  state、持有者与通知，X 侧更改一律延迟，直到解锁由 `_lock_exit` 按当前状态一次性
  落地。因此锁屏中途切常亮开关不会点亮锁屏、解锁后也不会留下与 state 不一致的 X。

## 与既有服务的边界

- `idle-lock.sh` / `dpms-auto.sh` **只读** state，不写；引擎不直接碰 xidlehook。
- 引擎改 `xset s` + `xset dpms`；`dpms-auto.sh` 只改 `xset dpms`（按电源），两边值一致，
  幂等。`xset s` 永远只由引擎保存/还原。
- **锁屏 quiet/defer（`locked=1`）**：`idle-lock.sh` 的 `handle_transition` 在
  `locked=1` 时直接 defer——不重复 apply、不更新 `applied_sig`、不碰 xset/xidlehook
  （锁屏前已在跑的 xidlehook 保持原样），解锁的 USR1（来自 `_lock_exit` 的
  `poke_services`）再让它按真实策略重评（`executable_idle-lock.sh:159-170`）；
  启动时若已 `locked=1` 则完全不起 xidlehook，`current_mode=locked`、`applied_sig=""`
  （`:203-208`），`ensure_xidlehook` 在 locked 期间也不 respawn（`:136-142`）。
  `dpms-auto.sh` 同理：`handle_transition` 在 `locked=1` 时 defer、不更新
  `applied_sig`、不碰 xset（`executable_dpms-auto.sh:104-108`）；启动时已锁则跳过
  首次 apply、`applied_sig=""`，解锁 USR1 后正常 apply（`:142-148`）。
- **lock.sh 钩子（controller）**：`lock.sh.tmpl` 在 i3lock 后台化（已持 grab、桌面
  不暴露）后 best-effort 调用 `timeout 2 keepawake _lock_enter --pid $$`
  （`enter_locked`，失败吞掉不影响锁屏，`executable_lock.sh.tmpl:38-41,93,140`）；
  EXIT trap 顺序固定为 **stop_esc_blank → exit_locked（`_lock_exit --pid $$`）→
  恢复 dunst**（`:62`），主路径与纯 `i3lock -c` fallback 两条都覆盖（fallback 在
  `:85-95` 同样 `enter_locked`）。`flock -n` 的第二实例在钩子之前就 `exit 0`
  （`:10-11`），不触发任何钩子。同时导出 `LOCK_BLANK_SEC`（默认 30，可覆盖，
  `:35-36`）供 esc-blank 读取。
- **esc-blank 状态机（锁屏期熄屏独占）**：`esc-blank.py` 只做 XI2 原始事件
  （RawKey/RawButton/RawMotion，绕过 i3lock 的主动 grab）→ 设备 id/code 解析 →
  喂给纯状态机模块 `esc_blank_state.LockDisplay`（`esc-blank.py:62-64,220-268`）；
  模块本身无 Xlib、无子进程（`esc_blank_state.py:1-10`）。状态只有 `lit`/`dark`：
  - ESC 按下且 `lit` → `xset dpms force off`（独立子进程）→ `dark`；
    ESC 按下且 `dark` → 只记 `lit`（X 已在投递原始事件前点亮面板），**不再**
    反复熄屏，并重开空闲计时；
  - ESC release 只清本 `(deviceid, code)` 的 down-state，**永不**改 state/timer
    （`esc_blank_state.py:138-211` 的 dispatch）；ESC 去重按 per-device：同 code
    被任一设备按住时视为 duplicate（消除 XI2 slave/master 镜像与 auto-repeat
    误触发，模块 docstring `:21-42`）；
  - 非 ESC 的 key/button press 与 motion → `lit`（仅 `dark → lit` 时记录日志，
    避免密码输入/指针移动刷屏）；非 ESC release 忽略；
    其他 GenericEvent 忽略；`force_off` 失败保持 `lit`（`esc-blank.py:240-268`、
    `esc_blank_state.py` 的 `_try_force_off`/`tick`）；
  - 空闲超时：默认 `LOCK_BLANK_SEC=30` 秒，仅当 keepawake state
    `active==1 && screen==1`（只读文件、零 fork，`esc-blank.py:115-136`）时在 `lit`
    到点执行一次 `force_off` → `dark`；disabled/读取失败则推迟 `max(blank_sec, 1s)`
    再查（非无限 polling，select timeout ≤1s，`esc_blank_state.py` 的 `tick`，
    `:222-249`）。日志带时间戳 + deviceid + 触发源
    （`esc-blank.py:69-72`、`esc_blank_state.py` 各 `_log` 点）。
  - 环境 seam：`ESC_BLANK_XSET`、`ESC_BLANK_KA_STATE`、`LOCK_BLANK_SEC`
    （`esc-blank.py:40-44,90-112,220`）。
- 合盖前锁屏的 `/usr/lib/systemd/system-sleep/50-lock` 不受影响：关常亮后行为与以前完全一致。

## 验证（可重复执行）

```bash
# 1) 引擎，完全隔离（不碰真会话）
export KEEPAWAKE_DIR=/tmp/kwv KEEPAWAKE_NO_INHIBIT=1 KEEPAWAKE_NO_NOTIFY=1 KEEPAWAKE_NO_EWW=1
rm -rf /tmp/kwv; ~/.config/eww/scripts/keepawake status --json
~/.config/eww/scripts/keepawake for 2s; sleep 3
~/.config/eww/scripts/keepawake status --json   # active=0 reason=expire

# 2) 真机：抑制器 + X 状态
K=~/.config/eww/scripts/keepawake
$K on;  systemd-inhibit --list --who=keepawake; xset q | grep -E "timeout:|Standby:"
$K off; xset q | grep -E "timeout:|Standby:"; systemd-inhibit --list --who=keepawake

# 3) 电源栈即时性 + 不churn
systemctl --user show -p NRestarts idle-lock.service dpms-auto.service
$K on --preset full; sleep 2; pgrep -ax xidlehook || echo "无 xidlehook（正确）"
$K off; sleep 2; pgrep -ax xidlehook            # 应回到 lock.sh 版本
systemctl --user show -p NRestarts idle-lock.service dpms-auto.service  # 必须不变

# 4) topic / bar
~/.config/eww/scripts/ewwstate dump | grep keepawake

# 5) 合盖路径（不真的合盖）——2026-12-10 起
grep -n '^SUSPEND_CMD' /usr/local/sbin/lid-watchdog   # 必须含 --check-inhibitors=no
~/.config/eww/scripts/keepawake status --json         # lid_ok="1" = 已部署
journalctl -t sleep-battery -n 3                     # 每次睡眠的实际耗电（cap%/mW）
# 端到端（会真的睡一下，RTC 40s 后自动醒）：
sudo rtcwake -m no -s 40 && sudo systemctl suspend --check-inhibitors=no
journalctl -g 'PM: suspend|sleep-battery' -n 4       # 应得到 ~40s 的完整周期
```

### 锁屏生命周期与 esc-blank（离线测试 + 真机验收）

```bash
# 0) 离线测试（不碰真会话）
#    verify-keepawake-lock.sh —— 锁屏 defer/落地全路径（隔离 KEEPAWAKE_DIR + 假 xset/systemctl）：
#      _lock_enter 只写 locked/lock_pid 且幂等、拒绝他 pid；locked=1 时
#      on/off/set/for/到期 均不执行 xset、不删 display.json；_lock_exit 按当前
#      active/screen 落地一次 apply 或 restore；旧锁 _lock_exit 被拒；
#      reconcile 对已死 lock_pid 清 locked 且不 force-on。
#    verify-esc-blank.py —— esc_blank_state.LockDisplay 纯状态机（假时钟/假 force_off）：
#      ESC lit→dark、dark 只回 lit 不再熄、release 不动 state/timer、
#      slave/master 镜像与 auto-repeat 去重、motion/非ESC press 回 lit、
#      force_off 失败保持 lit、空闲 tick 仅 active&&screen 时 force_off 一次、
#      disabled 时推迟一个 blank_sec。
scripts/tests/verify-keepawake-lock.sh
python3 scripts/tests/verify-esc-blank.py

# 1) 真机：锁屏期不被 force-on 点亮
K=~/.config/eww/scripts/keepawake
$K on --preset full
# 手动锁屏 ($mod+Shift+l) 后：
#   $K status 应含 locked=1、lock_pid=<lock.sh pid>；status --json 不得含 locked
#   空闲 LOCK_BLANK_SEC(默认30s) 后应熄屏一次，且不再被点亮
#   ESC 按下熄屏后，再按一次 ESC 只回亮不立刻再熄；release 不回亮
#   锁屏期间 $K off（或到期）只改 state；解锁后 X 应按当前状态还原（不残留 dpms 0 0 0）
# 解锁后：
$K status   # locked=0 lock_pid=0；xset q 的 timeout/Standby 与解锁前一致（常亮开时仍为 0）

# 2) 真机：解锁落地对称性（锁屏中途关常亮）
$K on; $mod+Shift+l 锁屏; $K off; 解锁
xset q | grep -E "timeout:|Standby:"   # 应回到 display.json 快照值，而非全 0

注意：`pgrep -af keepawake` 会匹配到你自己的 shell 命令行，检查持有者用
`pgrep -xa python3 | grep _hold`。

## 排障

| 症状 | 检查 |
|---|---|
| bar 图标不动 | `ewwstate status`；`ewwstate dump \| grep keepawake`；`tail /tmp/ewwstated.log` |
| 开了还锁屏 | `journalctl --user -u idle-lock -n 20`；应看到 `keepawake=none/blank`；`systemctl --user show -p MainPID` 看是否还在跑旧脚本（改完要 `chezmoi apply` + 重启该 unit） |
| 屏幕还是灭 | `xset q` 的 `timeout:` 是否 0；`display.json` 是否被正确保存/还原 |
| 合盖后不睡 / 掉电飞快 | `journalctl -t sleep-battery -n 5`（每次睡眠的实际耗电：`cap%/energy/mW`）；`systemctl status lid-watchdog`；三种故障形态：① `Operation denied due to active block inhibitor`（旧版，已修）② `The current polkit policy does not allow root to ignore inhibitors`（缺 polkit 规则）③ 有 `PM: suspend entry` 但几秒后就 `exit`（有设备/人把它叫醒） |
| 开着重启后失效 | 设计如此：状态在 `$XDG_RUNTIME_DIR`，重启/登出即清空（抑制器不跨会话泄漏） |
| 到期提醒没出现 | 先看 `dunstctl is-paused`（DND 开着就会被吞，不绕过）；再看会话是否本来就在提前量内（`for 40s` 不提醒）；`KEEPAWAKE_WARN_SEC=0` 也会关掉 |
| rofi 里搜不到「常亮」 | `ls ~/.local/share/applications/keepawake.desktop`；`desktop-file-validate` 它；`update-desktop-database ~/.local/share/applications`；rofi drun 缓存按目录 mtime 失效 |
| unit failed | `systemctl --user reset-failed idle-lock.service dpms-auto.service`；根因多为旧版 poke 用 kill-all |
| 锁屏后不熄屏（常亮开着时） | 先看 `~/.config/eww/scripts/keepawake status` 是否 `locked=1`（没置位=lock.sh 钩子没跑到，查 `timeout 2 _lock_enter` 是否被拒/超时）；`active=1 && screen=1` 才允许空闲熄屏（30s，`LOCK_BLANK_SEC`），`screen=0`/未开常亮时锁屏期不自动熄、松手等 X 默认 blanking；esc-blank 在跑吗：`pgrep -af esc-blank`，日志看触发源/deviceid；引擎不该在锁屏期 `force on`（若亮了又灭多半是旧版未部署 `locked` no-op）|
| 解锁不复亮 / 解锁后黑屏 | `_lock_exit` 是否执行：看 `keepawake status` 的 `locked` 是否清零；残留 `locked=1`+死 pid 时任一 CLI 的 reconcile 会清并 poke（不 force on），但若屏幕实际已解锁，下一次 `on/off` 会重新 apply/restore；查 `xset q` 与 `display.json` 是否还在（locked 期不删快照；被外部删了则走 dpms-auto poke 兜底）；esc-blank 的 dark 态在解锁后随 lock.sh 退出，不留 watcher |
| `locked` 残留（无人解锁也清不掉） | `cat ${XDG_RUNTIME_DIR}/keepawake/state` 看 `lock_pid` 是否还存活：pid 已死/`<=0` 时任一 CLI 命令（包括 `status`）先 reconcile 清除；pid 还活着但不是 lock.sh（pid 复用）→ `_lock_exit --pid <真 pid>` 才放行，勿手改 state 文件（flock 串行）；确认 lock.sh 已部署新模板（`grep -n _lock_enter ~/.config/i3/scripts/lock.sh`）|

## 决策记录

### 2026-12-28 · 锁屏生命周期 quiet/defer + esc-blank 纯状态机重写

**问题**：常亮（`preset=full`）开着时锁屏，仍有三处不对：① 锁屏后按 ESC/空闲
不熄屏（或刚熄就被引擎的 `xset dpms force on` 点回来）；② ESC 的 release/
auto-repeat 及 XI2 slave/master 镜像会把刚熄的屏立刻回亮或反复熄点；③ 锁屏
期间切换常亮开关会立刻动 X，解锁后 X 状态与 state 不一致。

**根因**：引擎与 `idle-lock`/`dpms-auto` 没有「锁屏在场」信号，锁屏期仍按解锁期
策略执行 `force on`/apply，esc-blank 的旧实现又把 release/auto-repeat 当新输入
处理、全局单布尔的 ESC down-state 经不起 slave/master 交错。

**方案**：state 尾部新增内部字段 `locked=1|0`、`lock_pid=<pid>`（append、默认 0、
旧文件缺字段默认 0；不进 `status --json`/eww topic、locked 变化不 bump gen、不重启
持有者；人读 `status` 可见；`activate do_off set extend` 均保留）。新增内部命令
`_lock_enter --pid`（只写两字段 + poke_services、不执行 xset、幂等、拒绝被其他存活
pid 持有）与 `_lock_exit --pid`（清两字段后按当前 `active/screen` 完整 apply 或
restore、再 poke；防旧锁释放新锁）。`locked=1` 时 `apply_display()`/
`restore_display()` 整体 no-op（不保存/不删 `display.json`、不执行 xset、不 poke
`dpms-auto`），`activate/for/set/off`/到期/低电/`lost` 只更新 state/holder/通知，
X 更改延迟到解锁由 `_lock_exit` 落地；`reconcile()` 发现 `locked=1` 且
`lock_pid<=0`/已死 → 清两字段 + poke_services（不 force on；若 desired 不是
`active=1 && screen=1` 则顺带 `restore_display()` 收回被延迟的 display.json 快照）。

`idle-lock.sh`/`dpms-auto.sh` 只读新增 `locked`：`handle_transition` 在 `locked=1`
时 defer（不 apply、不更新 `applied_sig`、不碰 xset/xidlehook），启动时若
`locked=1` 跳过首次 apply、`applied_sig=""`，解锁 USR1 后正常 apply；idle-lock
在 locked 期间不 respawn xidlehook（`current_mode=locked`）。

`lock.sh.tmpl` 新增生命周期钩子：i3lock 后台化后 best-effort
`timeout 2 keepawake _lock_enter --pid $$`（失败不影响锁屏），EXIT trap 顺序为
**stop_esc_blank → exit_locked（`_lock_exit --pid $$`）→ 恢复 dunst**，主路径与
fallback 均覆盖；`flock` 第二实例在钩子前退出、不触发钩子；导出
`LOCK_BLANK_SEC`（默认 30，可覆盖）。

`esc-blank.py` 重写为使用新纯状态机模块 `dot_config/i3/scripts/esc_blank_state.py`
（无 Xlib/无子进程）：状态 `lit`/`dark`；ESC `lit` → `xset dpms force off` → `dark`；
ESC `dark` → 仅 `lit`（不再反复熄屏）、点亮后重开空闲计时；ESC release 只清
per-`(deviceid, code)` down-state，永不改变 state/timer；ESC 去重按 per-device 且
同 code 被任一设备按住时视为 duplicate（消除 XI2 slave/master 镜像与 auto-repeat
误触发）；非 ESC key/button press 与 motion → `lit`（仅 dark→lit 记日志）；
非 ESC release 忽略；其他 GenericEvent 忽略；`force_off` 失败保持 `lit`。
空闲超时默认 `LOCK_BLANK_SEC=30` 秒，仅当 keepawake state
`active==1 && screen==1`（只读文件）时在 `lit` 到点执行一次 `force_off` → `dark`；
disabled/失败则推迟 `max(blank_sec, 1s)` 再查（非无限 polling，select timeout ≤1s）。
日志带时间戳 + deviceid + 触发源。环境 seam：
`ESC_BLANK_XSET`、`ESC_BLANK_KA_STATE`、`LOCK_BLANK_SEC`。

**契约**：`locked`/`lock_pid` 只属内部状态（不进 JSON/topic），是引擎与
`idle-lock`/`dpms-auto`/`esc-blank` 共读一份 state 的 quiet/defer 信号；锁屏期
熄屏权独占转移给 esc-blank，解锁时一次性对齐 X。`LOCK_BLANK_SEC=30` 只在
`active==1 && screen==1` 时生效，解锁会话永不熄屏（esc-blank 随 lock.sh 退出）。

**验证**：离线 `scripts/tests/verify-keepawake-lock.sh`（_lock_enter/_exit、
defer no-op、到期/低电延迟、stale lock_pid 清理、旧锁拒绝）与
`scripts/tests/verify-esc-blank.py`（`LockDisplay` 状态机全路径，假时钟/假
force_off、per-device 去重、空闲 tick 窗口）；真机验收见「验证」章节锁屏段
（锁屏后 30s 熄屏且不回亮、ESC 只切换一次、解锁后 X 与 state 一致）。

### 2026-12-10 · 反向决议：合盖强制挂起（忽略抑制锁）

**事故**：12-09 18:11:56 合盖（`keepawake` preset=full，屏幕轴让 DPMS 永不触发）→
`lid-watchdog` 每 11s 调 `systemctl suspend`，全部被 logind 拒绝
（`Operation denied due to active block inhibitor`，即 L3 那把锁）→ 997 次之后，
21:15 电池跌破 15% 触发引擎自己的兜底才终于挂起。
**合盖后 3 小时 04 分全速运行 ≈ 半个电池（~30Wh / ~10W）**；随后 10h55m s2idle
只掉不到 5%。夜里那半段不是问题，白天的三小时才是。

**决定**：合盖是物理意图，优先于一切软件抑制锁。`lid-watchdog` 的 `SUSPEND_CMD`
默认改为 `systemctl suspend --check-inhibitors=no`——只跳过 block 型否决权，
正常 sleep 路径（fs sync、单元排序、delay 抑制窗口）不变。
`lid` 轴从此是无效果的兼容字段，rofi 状态行的「合盖仍会挂起」第一次成为事实。

**第二道闸门（同日下午实测踩到）**：logind 的 `suspend-ignore-inhibit` polkit
动作是 `auth_admin_keep`，**root 也要认证**，所以只改命令时 `systemctl` 返回
`InteractiveAuthorizationRequired`，合盖依旧不睡。补了
`/etc/polkit-1/rules.d/50-eos-logind-root-ignore-inhibit.rules`（仅 uid 0 +
suspend/hibernate）后才真正生效。验收方式：常亮开着（block 锁在手）时
`sudo rtcwake -m no -s 40 && sudo systemctl suspend --check-inhibitors=no`
应得到一个 ~43s 的完整 `PM: suspend entry/exit` 周期。

**为何不保留「合盖不睡」**：那正是这次事故的形态——盖着盖子的笔电在包里/桌上
全速跑 10W，而 UI 完全看不出来（bar 图标只表示「常亮开着」）。真要合盖不睡
（如长任务），显式 `systemd-inhibit --what=sleep` 比一个常亮开关更诚实。

**配套**：`/usr/lib/systemd/system-sleep/60-battery-log`（eos-bootstrap）把每次
睡眠的 `cap%/energy/mW` 写进 journal：`journalctl -t sleep-battery`，
以后「合盖一晚掉多少」是测量而不是猜测。两种占位说明为什么没有速率：
`(on AC)` = 两端都在充电（速率无意义）、`(short)` = 睡得不到 5 分钟
（唤醒那 3~4 秒的全速开销会把平均值拉高，短窗口不可读）。

**推翻 2026-12-02 的「将来要做的具体改动」**：让 `lid-watchdog` 读 keepawake
锁并主动不挂起的那套补丁**不再实施**；`lid_ok` 探测改为查 `--check-inhibitors=no`
（=「合盖必挂起」已部署）。注意 12-02 → 12-10 之间的实际行为是「合盖不挂起」，
但那个效果是**事故性地**来自 L3 的 sleep 锁，不是那段补丁——旧文档把因果写反了。

### 2026-12-02 · L4 合盖暂不实现（保留方案，已被 2026-12-10 推翻）

**决定**：本次不修改 `~/Workspace/Misc/eos-bootstrap`，`lid_watchdog` 保持原样；
常亮开启时**合盖仍会挂起**。UI/文档明示这一点（rofi 状态行写"合盖仍会挂起"，
JSON 里 `lid_ok="0"`）。

**理由**：L4 需要跨仓库改系统级 root 服务（`ansible/roles/power/files/lid-watchdog`
+ 一次 ansible/sudo 部署），收益只覆盖"合盖"这一场景，风险与影响面不成比例；
用户态部分已能阻止所有**主动**挂起（i3 电源菜单 / systemctl / loginctl / logind idle）。

**将来要做的具体改动**（届时按此实施，接口已预留）：

在 `lid-watchdog` 的 loop 里，发起挂起前增加一次只读检查——不引入新的 root 写路径：

```bash
# 常亮持有者会在 logind 注册 --who=keepawake 的抑制锁；root 也能只读查看。
INHIBIT_CHECK="${INHIBIT_CHECK:-systemd-inhibit --list --no-legend --who=keepawake --what=sleep}"
...
if $INHIBIT_CHECK | grep -q .; then
    (( inhibit_logged )) || { log "suspend inhibited by keepawake"; inhibit_logged=1; }
    closed_since=0     # 合盖不触发；开盖后再合盖会重新计时
    continue-ish
fi
```

配套：部署后 `lid_ok` 探测（collector 里查 `/usr/local/sbin/lid-watchdog` 是否含
`keepawake`）会自动变 `"1"`，rofi 状态行改为显示"合盖不挂起"，无需改引擎。
另需在 `eos-bootstrap` 侧加 `INHIBIT_CHECK` 到该 role 的文档/变量说明，并保留
`systemctl --user` 不可用（root 上下文）时的降级路径。
