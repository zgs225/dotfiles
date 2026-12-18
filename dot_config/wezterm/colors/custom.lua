local theme = require('colors.theme')
local palette = theme.palette
local tokens = theme.tokens

local M = {}

M.background = palette.background
M.palette = palette
M.tokens = tokens

---Build the WezTerm color table from Song Modern tokens.
---@return table
function M.build_colors()
   return {
      foreground = palette.foreground,
      background = palette.background,
      cursor_bg = palette.cursor_bg,
      cursor_fg = palette.cursor_fg,
      cursor_border = palette.cursor_border,
      selection_bg = palette.selection_bg,
      selection_fg = palette.selection_fg,
      split = palette.split,
      visual_bell = palette.visual_bell,
      scrollbar_thumb = palette.scrollbar_thumb,
      compose_cursor = palette.compose_cursor,
      ansi = palette.ansi,
      brights = palette.brights,
      tab_bar = {
         -- Flat mounting band: active tab is marked by a celadon jie-yin
         -- glyph + text (events/tab-title.lua), never by a filled block.
         background = tokens.bg_base,
         active_tab = {
            bg_color = tokens.bg_base,
            fg_color = tokens.accent,
         },
         inactive_tab = {
            bg_color = tokens.bg_base,
            fg_color = tokens.fg_muted,
         },
         inactive_tab_hover = {
            bg_color = tokens.bg_base,
            fg_color = tokens.fg_primary,
         },
         new_tab = {
            bg_color = tokens.bg_base,
            fg_color = tokens.fg_muted,
         },
         new_tab_hover = {
            bg_color = tokens.bg_base,
            fg_color = tokens.fg_primary,
         },
      },
   }
end

return M
