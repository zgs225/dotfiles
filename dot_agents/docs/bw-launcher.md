# BW Launcher — rofi 里的 Bitwarden 密码面板

`$mod+space` 启动器里输入 `bw` 前缀即可打开（`bw <关键词>` 直接带筛选词进入）：
回车复制选中条目的主密码，`Alt+Return` 打开该条目的动作菜单。数据来自 rbw，
面板只显示条目名与用户名；本次补充的是**不可见的 URL 搜索词**——把条目的
网址/域名/路径片段作为 rofi 的 `meta` 字段喂给筛选器，命中却不在界面上显示。

## 一句话架构

```
$mod+space（i3）─▶ ~/.config/i3/scripts/launcher.sh  （通用前缀路由）
  └─ 输入前缀 "bw" ─▶ chain bw ─▶ rofi -show bw -modi "bw:launcher.sh --mod bw"
       │               （-kb-custom-1 Alt+Return）
       ├─ bw_init：rbw unlocked? 否 ─▶ 解锁/续期行
       │    rbw list --raw ─▶ python ─▶ 行（display + info:entry:<uuid> + meta:<terms>）
       │    锁定态动作 ─▶ ~/.local/bin/rbw-renew-login、~/.local/bin/rbw-sync
       └─ bw_select：
            info=entry:<uuid> 且 ROFI_RETV!=10 ─▶ bw_copy pass（rbw get）
            info=entry:<uuid> 且 ROFI_RETV=10  ─▶ bw_actions（rbw get --raw）
            info=copy:*                         ─▶ bw_copy（pass/user/totp/uri）
```

## 行协议

每条条目一行：文本后一个 `\0`，其后键值对之间用 `\x1f` 分隔（键与值也由
`\x1f` 分隔）：

```
<display>\0icon\x1fdialog-password\x1finfo\x1fentry:<uuid>[\x1fmeta\x1f<terms>]
```

- `display` 为 `名称 — 用户名`，无用户名时仅名称。
- 底部固定行：锁定保险库、同步、续期会话（重新登录）；锁定态只有解锁/续期。
- 头部：`no-custom true`、`use-hot-keys true`，以及一行提示 `message`。

## URL 搜索词（meta）规则

对每条有 `uris` 的条目（兼容字符串、`{"uri": ...}` 字典、以及
`iosapp://file://` 这类嵌套 scheme），生成并去重以下词条写入 `meta`：

1. 原始 uri；去掉 scheme 的 uri（嵌套则再剥一层）。
2. host（含端口，去 userinfo）；`www.` 开头的再补一份去 `www.` 的 host。
3. path/query/fragment 按非 `[A-Za-z0-9._-]` 切出的长度 ≥3 片段。
4. 每个词条同时带小写副本；控制字符先清洗为空格再按空白切分。

可搜索示例：`github.com`、去 `www.` 的 `10010.com`、粘贴完整带 `?` 参数的
URL、路径里的用户名 `chendanqi`（同域名多条靠路径区分）、多词 `kyfw 12306`；
大小写不敏感。`meta` 参与筛选，但界面显示文本零变化。

## 行为契约

- Enter = 复制密码；`Alt+Return` = 动作菜单（复制密码 / 用户名 / TOTP / URI，
  `ROFI_INFO` 携带 `copy:*`；条目行携带 `entry:<uuid>`）。
- 剪贴板 30s 后**无条件清空**（独立后台进程，死信不依赖面板存活）。
- 密码/TOTP 永不出现在行文本、`ROFI_INFO` 或进程参数中：行只带 UUID，
  复制路径 rbw → shell 变量 → xclip（脚本头部注释即此契约）。

## 本次边界

不做：行内显示域名、新增「在浏览器打开网址」动作、改主题/筛选算法/其它模块、
新增依赖。已知边界：同域名多条（账号不同或仅路径不同）会全部命中供选择；
rofi `meta` 不显示命中原因（在 `Alt+Return` 菜单可见 URI）；非 http scheme
原样保留。

## 验证与文件

验证在隔离 Xvfb 中完成（不使用真实 `DISPLAY=:0`）：核对行协议格式、真实库
快照上的命中集、新旧显示文本一致、视觉零差异。

| 源（chezmoi repo） | 目标 / 用途 |
|---|---|
| `dot_config/i3/scripts/launcher.d/bw.sh` | `~/.config/i3/scripts/launcher.d/bw.sh`，bw 模块全部逻辑 |
| `dot_config/i3/scripts/launcher.d/common.sh` | `~/.config/i3/scripts/launcher.d/common.sh`，前缀路由/`register_module`/`row` |
| `dot_config/i3/scripts/executable_launcher.sh` | `~/.config/i3/scripts/launcher.sh`，启动器入口 |
| `dot_local/bin/executable_rbw-sync` | `~/.local/bin/rbw-sync`，单飞同步（`--source`） |
| `dot_local/bin/executable_rbw-renew-login` | `~/.local/bin/rbw-renew-login`，会话检查/续期 |
