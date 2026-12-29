require("java").setup {
  jdtls = {
    version = "v1.43.0",
  },

  lombok = {
    version = "nightly",
  },

  -- load java test plugins
  java_test = {
    enable = true,
    version = "0.40.1",
  },

  -- load java debugger plugins
  java_debug_adapter = {
    enable = true,
    version = "0.58.1",
  },

  spring_boot_tools = {
    enable = true,
    version = "1.55.1",
  },

  jdk = {
    -- install jdk using mason.nvim
    auto_install = true,
    version = "17.0.2",
  },
}

local function resolve_java_home()
  if vim.fn.has("mac") == 1 then
    local mac_home = vim.fn.trim(vim.fn.system({ "/usr/libexec/java_home", "-v", "21" }))
    if mac_home ~= "" and vim.fn.isdirectory(mac_home) == 1 then
      return mac_home
    end
  end
  local candidates = vim.fn.glob("/usr/lib/jvm/*21*", false, true)
  return candidates[1] or ""
end

local on_attach = require("nvchad.configs.lspconfig").on_attach
local on_init = require("nvchad.configs.lspconfig").on_init
local capabilities = require("nvchad.configs.lspconfig").capabilities

require("nvim.lsp").config("jdtls", {
  on_attach = function(client, bufnr)
    on_attach(client, bufnr)
    -- use plugin to display diagnostic messages
    vim.diagnostic.config { virtual_text = false }

    vim.opt_local.tabstop = 4
    vim.opt_local.shiftwidth = 4

    if client.server_capabilities.inlayHintProvider then
      vim.lsp.buf.inlay_hints(bufnr, true)
    end
  end,
  on_init = on_init,
  capabilities = capabilities,
  settings = {
    java = {
      runtimes = {
        {
          name = "OpenJDK-21",
          path = resolve_java_home(),
          default = true,
        },
      },
      eclipse = {
        downloadSources = true, -- 启用下载源代码功能
      },
      implementationsCodeLens = {
        enabled = true, -- 启用实现的代码透镜
      },
      referencesCodeLens = {
        enabled = true, -- 启用引用的代码透镜
      },
      inlayHints = {
        parameterNames = {
          enabled = "all", -- 启用所有参数名称提示
        },
        typeHints = {
          enabled = true,
        },
      },
      saveActions = {
        organizeImports = true,
      },
      format = {
        enabled = true,
        settings = {
          profile = "GoogleStyle",
        },
      },
    },
  },
})
