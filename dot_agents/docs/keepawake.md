# KeepAwake — 常亮（不锁屏 / 不熄屏 / 不睡眠）

一台 i3 + eww + rofi 的 X11 笔电上，让"电脑别锁、别熄屏、别睡"看起来是一件事，
实际是**四条互不相干的链路**。这个功能把它们收进一个开关，并且只在一条状态文件上做
判断，避免出现"关了常亮但 DPMS 还是 0"这类分叉状态。

## 一句话架构

```
rofi 菜单 / eww bar / i3 热键 / rofi 应用条目
        │
        ▼
~/.config/eww/scripts/keepawake          (sh 包装 → keepawake.py，CLI + 引擎)
        │  写 $XDG_RUNTIME_DIR/keepawake/state  (原子 + flock)
        │  起/停 systemd-inhibit 持有者进程 _hold（到期/低电自毁）
        │  xset s / xset dpms 精确保存与还原
        │  systemctl --user kill --kill-whom=main --signal=USR1（即时通知电源栈）
        ▼
ewwstate collector keepawake.py (1s 纯文件读) → topic `keepawake` → eww deflisten (inotify)
        ▲
        └── idle-lock.sh / dpms-auto.sh 各自读同一份 state（bash 内建，零 fork）
```

## 四条链路（为什么要四个开关）

| 杠杆 | 实际拦的东西 | 实现 | 现状 |
|---|---|---|---|
| L1 空闲锁屏 | `idle-lock.service` 里的 xidlehook 定时器 | `idle-lock.sh` 读 state：`active` 时停掉 xidlehook；`screen=0` 时保留 xidlehook 但把锁命令换成 `true`（允许熄灭、永不锁） | 已生效 |
| L2 熄屏 | X server 自身的 blanking（默认 `s 600`，`prefer blanking: yes`）+ DPMS | 引擎 `xset s off` / `xset s reset` / `xset +dpms` / `xset dpms 0 0 0` / `xset dpms force on`；关闭时按 `xset q` 快照**逐项还原** | 已生效 |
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
```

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
$K set screen=0,sleep=1   # 立即改单轴（会重启持有者、必要时还原/接管 X）
```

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
  关闭，避免"文件说开着、实际没锁"。

## 与既有服务的边界

- `idle-lock.sh` / `dpms-auto.sh` **只读** state，不写；引擎不直接碰 xidlehook。
- 引擎改 `xset s` + `xset dpms`；`dpms-auto.sh` 只改 `xset dpms`（按电源），两边值一致，
  幂等。`xset s` 永远只由引擎保存/还原。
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

## 决策记录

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
