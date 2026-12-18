local wezterm = require('wezterm')
local gpu_adapters = require('utils.gpu_adapter')
local platform = require('utils.platform')()
local fonts = require('config.fonts')
local colors = require('colors.custom').build_colors()
local tokens = require('colors.theme').tokens

local function pick_gpu()
   if platform.is_linux then
      local igpu_gl = gpu_adapters:pick_manual('Gl', 'IntegratedGpu')
      if igpu_gl then
         return igpu_gl
      end
   end
   return gpu_adapters:pick_best()
end

local power_preference = platform.is_linux and 'LowPower' or 'HighPerformance'

return {
   animation_fps = 60,
   max_fps = 60,
   front_end = 'WebGpu',
   webgpu_power_preference = power_preference,
   webgpu_preferred_adapter = pick_gpu(),

   -- color scheme: Song Modern tokens only (colors/custom.lua); no third-party
   -- scheme is loaded, so every ANSI slot traces back to data.colors.
   colors = colors,

   -- background (overlay tint matches utils/backdrops.lua:_set_opt)
   background = {
      {
         source = { File = wezterm.GLOBAL.background },
         horizontal_align = 'Center',
      },
      {
         source = { Color = tokens.bg_base },
         height = '100%',
         width = '100%',
         opacity = 0.82,
      },
   },

   -- scrollbar
   enable_scroll_bar = false,

   -- tab bar: visible, but hidden while there is only a single tab — tmux
   -- manages windows via its own (transparent) status bar, so the strip only
   -- appears when native wezterm tabs actually carry information.
   -- The tab bar is a separate GPU layer that cannot render background
   -- images; it is styled as a flat mounting band with the song-liquid-glass
   -- chrome tokens (colors/custom.lua, events/tab-title.lua).
   enable_tab_bar = true,
   hide_tab_bar_if_only_one_tab = true,
   tab_max_width = 28,

   -- window (balanced padding around the terminal content)
   window_padding = {
      left = 10,
      right = 10,
      top = 10,
      bottom = 10,
   },
   window_close_confirmation = 'NeverPrompt',
   window_frame = {
      active_titlebar_bg = tokens.bg_base,
      inactive_titlebar_bg = tokens.bg_base,
      active_titlebar_fg = tokens.fg_primary,
      inactive_titlebar_fg = tokens.fg_muted,
      active_titlebar_border_bottom = tokens.ink,
      inactive_titlebar_border_bottom = tokens.ink,
      button_bg = tokens.bg_elevated,
      button_fg = tokens.fg_secondary,
      button_hover_bg = tokens.ink_strong,
      button_hover_fg = tokens.fg_primary,
      font = fonts.font,
      font_size = fonts.font_size,
   },
   -- inactive pane stays legible: only a gentle tone-down
   inactive_pane_hsb = {
      saturation = 0.95,
      brightness = 0.85,
   },
}
