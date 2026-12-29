# 绝对路径 lint（harness 约束）

## 规则

跟踪的源文件（脚本、配置、模板、文档）不得写死绝对路径字面量；跨设备可移植的写法是 `~/`、`$HOME`、`${HOME}`、`{{ .chezmoi.homeDir }}`、systemd 的 `%h` 或 PATH 查找。

结构性豁免（不视为违规）：shebang 行；URL scheme；规范 OS 路径根（usr、bin、sbin、etc、var、tmp、lib、boot、mnt、media、srv、run、proc、sys、dev、nix、Applications、Library、System、Volumes、private）。约定这些位置在所有机器上含义一致。

严格禁止：用户目录（home、Users）、root 用户目录（root）、Windows 盘符路径、`file://` 后跟绝对路径、以及非规范安装根（如 opt）——除非显式登记豁免。

## 豁免机制

- 行内注释：在对应行写 `abs-path-allow: <reason>`（shell、python、yaml、zsh 等支持注释的文件）；只有标记没有 reason 也会报错。
- 中央清单：`scripts/tests/abs-path-allowlist.json`，每项包含 `file`、`match`（路径字面量片段）、`platform`（`any`/`linux`/`darwin`/`windows`/`remote`）、`reason`；禁止通配 `file`，清单中不再命中的陈旧条目会让检查失败。
- 结构性豁免之外的所有违规统一输出 `file:line:col  token  — 建议`；任何解析/配置错误 exit 2，不静默跳过。

## 命令

```bash
node scripts/tests/lint-abs-paths.mjs          # 全量 lint，违规 exit 1
node scripts/tests/lint-abs-paths.mjs --json   # 机器可读输出
node scripts/tests/lint-abs-paths.mjs --report # 仅统计（按文件/前缀）
node scripts/tests/lint-abs-paths.mjs --files a b  # 仅扫指定文件
node scripts/tests/test-lint-abs-paths.mjs     # 17 项自测（临时目录造 fixture）
node scripts/verify.mjs --stage static         # harness 静态门禁
```

## Harness 接入

`harness.config.json` 的 static 阶段包含 `abs-paths` 与 `abs-paths-test` 两个步骤；`package.json` 提供对应 scripts。`harness.config.json`、`package.json`、`runs/`、`scripts/` 在 `.chezmoiignore` 中排除，只留仓库、不落地到 `$HOME`。

## 验证矩阵

三台设备运行同一条命令并保持 0 违规：本机 `devbook-eos`（Linux）、`eos-vm`（真实 source 在 `workspace/dotfiles`）、`macmini`（真实 source 在 `dotfiles`）；macOS 上额外验证模板化文件（`wechat2.desktop.tmpl`、`settings.json.tmpl`、`private_cordis.patch.yml.tmpl`）按 `.chezmoi.homeDir` 渲染为当前用户的 home 绝对路径。
