vim.g.base46_cache = vim.fn.stdpath "data" .. "/nvchad/base46/"
vim.g.mapleader = ","

-- keep ~/.local/state/nvim/shada clean: no concurrent-ShaDa-write leftovers
-- (see lua/configs/shada.lua for the long explanation)
require "configs.shada"

-- bootstrap lazy and all plugins
local lazypath = vim.fn.stdpath "data" .. "/lazy/lazy.nvim"

if not vim.uv.fs_stat(lazypath) then
  local repo = "https://github.com/folke/lazy.nvim.git"
  vim.fn.system { "git", "clone", "--filter=blob:none", repo, "--branch=stable", lazypath }
end

vim.opt.rtp:prepend(lazypath)

local lazy_config = require "configs.lazy"

-- load plugins
require("lazy").setup({
  {
    "NvChad/NvChad",
    lazy = false,
    branch = "v2.5",
    import = "nvchad.plugins",
    config = function()
      require "options"
    end,
  },

  { import = "plugins" },
}, lazy_config)

-- load theme: base46 caches are compiled Lua, so rebuild them when the
-- chadrc theme changes or its lua/themes/<name>.lua source is newer than the
-- cache (e.g. after a chezmoi apply on another machine). Otherwise just load
-- the compiled cache as before.
local function load_base46_theme()
  local cache = vim.g.base46_cache
  local theme = require("chadrc").base46.theme
  local marker = cache .. ".theme"
  local cached_theme = ""
  local marker_file = io.open(marker, "r")
  if marker_file then
    cached_theme = marker_file:read("*a") or ""
    marker_file:close()
  end
  local built = vim.uv.fs_stat(cache .. "defaults")
  local src = vim.uv.fs_stat(vim.fn.stdpath "config" .. "/lua/themes/" .. theme .. ".lua")
  local stale = cached_theme ~= theme
    or not built
    or (src and built and src.mtime.sec > built.mtime.sec)
  if stale then
    require("base46").load_all_highlights()
    local out = io.open(marker, "w")
    if out then
      out:write(theme)
      out:close()
    end
  else
    dofile(cache .. "syntax")
    dofile(cache .. "defaults")
    dofile(cache .. "statusline")
    dofile(cache .. "tbline")
  end
end

load_base46_theme()

require "nvchad.autocmds"

vim.schedule(function()
  require "mappings"
end)
