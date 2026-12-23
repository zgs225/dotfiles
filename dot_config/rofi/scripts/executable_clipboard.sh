#!/usr/bin/env bash
# rofi 剪贴板 modi + 预览渲染入口。
#
# 架构：同一份 clipboard.py 分两种模式运行——
#   1) 列表模式（默认）：读 `greenclip print`，写一份快照，按 rofi script 协议
#      输出 `<文本>\0info\x1f<idx>\x1ficon\x1f<thumbnail://key>\n`。列表文本截断
#      到 110 字符，避免超长条目每帧喂给 Pango；选中后按 info 行号回查快照。
#   2) 预览模式（`--preview <key> <output> <size>`）：按 key 里的 md5 找回原始
#      条目，按主题颜色用 Pango/Cairo（文本）或 GdkPixbuf（图片）渲染竖版 PNG，
#      交给 rofi 的 preview-cmd 缓存展示。
# 性能：列表模式只做纯 Python 字节处理与一次 greenclip 调用；gi/cairo 等重型
# 依赖全部延迟到预览路径才 import。
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec /usr/bin/python3 "$script_dir/clipboard.py" "$@"
