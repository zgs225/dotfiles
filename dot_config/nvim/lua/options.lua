require "nvchad.options"

local o = vim.o
o.cursorlineopt = "both" -- to enable cursorline!
o.swapfile = false
o.cmdheight = 0
o.autoread = true

-- file type detects

local detect_gotmpl = {
  function()
    if vim.fn.search("{{.+}}", "nw") then
      return "gotmpl"
    end
  end,
  { priority = 200 },
}

vim.filetype.add {
  extension = {
    gotmpl = "gotmpl",
  },

  pattern = {
    [".*/templates/.*%.tmpl"] = detect_gotmpl,
    [".*/templates/.*%.yaml"] = detect_gotmpl,
    [".*%.yaml.tmpl"] = detect_gotmpl,
  },
}

-- Makefile 特定设置
vim.api.nvim_create_autocmd("FileType", {
  pattern = "make",
  callback = function()
    vim.opt_local.expandtab = false
    vim.opt_local.tabstop = 4
    vim.opt_local.shiftwidth = 4
    vim.opt_local.list = true
    vim.opt_local.listchars = { tab = "→ ", trail = "·" }
  end,
})

-- Remote clipboard: over SSH, send yanks to the local machine's clipboard.
-- Inside tmux force the tmux provider (DISPLAY may point at the remote X
-- server and would otherwise win auto-detection); outside tmux use a
-- copy-only OSC52 provider whose paste returns this session's cache
-- (WezTerm ignores OSC52 read queries, so real paste goes via the
-- terminal's bracketed paste, e.g. Alt+V in WezTerm).
local function env_set(name)
  local v = vim.env[name]
  return v ~= nil and v ~= ""
end
vim.opt.clipboard = "unnamedplus"
if vim.fn.has("mac") == 0 and (env_set("SSH_CONNECTION") or env_set("SSH_TTY")) then
  if env_set("TMUX") then
    vim.g.clipboard = "tmux"
  else
    local osc52 = require("vim.ui.clipboard.osc52")
    local last = {}
    local function copy(reg)
      local send = osc52.copy(reg)
      return function(lines, rt)
        last[reg] = { lines, rt }
        send(lines)
      end
    end
    local function paste(reg)
      return function()
        return last[reg]
          or last[reg == "+" and "*" or "+"]
          or { vim.fn.getreg("0", 1, true), "v" }
      end
    end
    vim.g.clipboard = {
      name = "OSC 52 (copy only)",
      copy = { ["+"] = copy("+"), ["*"] = copy("*") },
      paste = { ["+"] = paste("+"), ["*"] = paste("*") },
    }
  end
end
