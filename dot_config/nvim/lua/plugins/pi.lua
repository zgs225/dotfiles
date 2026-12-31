-- π² (pi2.nvim) — 迁移见 https://git.yuez.me/yuez/pi2.nvim/issues/133
-- 本文件只保留个人偏好；布局 / 面板 / 对齐 / 时间戳等均交给插件默认。
-- 迁移前快照：~/.config/nvim/lua/plugins/pi.lua.bak-2026-12-01
return {
  {
    "https://github.com/zgs225/pi2.nvim.git",
    -- Dev escape hatch: point lazy at a feature worktree by launching nvim
    -- with PI_DEV_DIR set (nil = normal installed path). See pi.nvim G23.
    dir = vim.env.PI_DEV_DIR or nil,
    dependencies = {
      { "HakonHarnes/img-clip.nvim", opts = { default = { drag_and_drop = { enabled = false } } } },
    },
    -- 冷启动 stub：首次按键触发加载。加载后插件自己注册六个全局入口
    -- (<leader>ap/aP/am/aM/as/at)，这两个 stub 被同名 lhs 覆盖，行为一致。
    keys = {
      {
        "<leader>ap",
        function()
          require("pi").toggle { layout = "side" }
          require("pi").focus_chat_prompt()
        end,
        desc = "π²: toggle",
      },
      {
        "<leader>aP",
        function()
          require("pi").new_tab()
        end,
        desc = "π²: new tab",
      },
    },
    opts = {
      -- Agent-only Gitea identity (pi-bot) wrapper; see ~/.config/pi/gitea-bot-env.sh.
      cli = { bin = vim.fn.expand("~/.local/bin/pi-gitea-bot") },
      -- 模型列表不设 models.cycle：select_model 会自动镜像 pi 后端 scope
      -- （settings.json 的 enabledModels=cliproxyapi/**，经 pi2 的 scoped-models
      -- bridge 写入 scope 文件）；在此再设 cycle 只会多一层易漂移的本地清单。
      -- select_model_all 仍是全量目录，按设计保留。
      vision = { model = "cliproxyapi/deepseek-flash", status_message = "描影…" },
      -- 会话标题生成用的模型；长度上限用默认 40（侧栏按真实列宽截断）
      title = { model = "cliproxyapi/siliconflow/deepseek-v3.2" },
      abort = { timeout = 1500, message = "再按一次 <Esc> 中断当前回合" },
      -- 查看被查看会话的 todo 时自动展开 footer 面板
      subagent = { viewer = { todo = { auto_open = true } } },
      verbs = {
        use_defaults = false,
        pairs = {
          { "研墨", "墨成" },
          { "运笔", "笔歇" },
          { "调釉", "釉匀" },
          { "入窑", "窑开" },
          { "烧造", "器成" },
          { "候火", "火温" },
          { "装裱", "裱成" },
          { "铺绢", "绢展" },
          { "题款", "款落" },
          { "钤印", "印定" },
          { "临帖", "帖就" },
          { "刻版", "版成" },
          { "点茶", "茶熟" },
          { "碾香", "香成" },
          { "洗笔", "笔净" },
          { "抚琴", "琴歇" },
          { "听雨", "雨霁" },
        },
      },
    },
    config = function(_, opts)
      require("pi").setup(opts)
    end,
    init = function()
      vim.api.nvim_create_autocmd("BufWinEnter", {
        group = vim.api.nvim_create_augroup("PiWindowPadding", { clear = true }),
        callback = function()
          local ft = vim.bo.filetype
          if ft == "pi-chat-history" or ft == "pi-chat-prompt" or ft == "pi-chat-attachments" then
            local win = vim.api.nvim_get_current_win()
            vim.schedule(function()
              if vim.api.nvim_win_is_valid(win) then
                vim.wo[win].signcolumn = "yes:1"
              end
            end)
          end
        end,
      })
      vim.api.nvim_create_autocmd("FileType", {
        group = vim.api.nvim_create_augroup("PiBufferKeys", { clear = true }),
        pattern = { "pi-chat-history", "pi-chat-prompt" },
        callback = function(args)
          local leaders = {
            s = {
              function()
                require("pi").resume_session()
              end,
              "Pi: resume session",
            },
            n = {
              function()
                require("pi").new_session()
              end,
              "Pi: new session",
            },
            m = {
              function()
                require("pi").select_model()
              end,
              "Pi: select model",
            },
            M = {
              function()
                require("pi").select_model_all()
              end,
              "Pi: select all models",
            },
            h = {
              function()
                require("pi").focus_chat_history()
              end,
              "Pi: focus history",
            },
            p = {
              function()
                require("pi").focus_chat_prompt()
              end,
              "Pi: focus prompt",
            },
            t = {
              function()
                require("pi").tree()
              end,
              "Pi: session tree (:PiTree)",
            },
            c = { "<Cmd>PiNewTab<CR>", "Pi: open in new tab" },
            e = { "<Cmd>PiSessions<CR>", "Pi: toggle sessions bar" },
          }
          for key, spec in pairs(leaders) do
            vim.keymap.set({ "n", "i" }, "<C-g>" .. key, spec[1], { buffer = args.buf, desc = spec[2] })
          end

          local function win_nav(dir)
            if vim.api.nvim_get_mode().mode ~= "n" then
              vim.cmd "stopinsert"
            end
            vim.cmd("wincmd " .. dir)
          end
          for _, dir in ipairs { "h", "j", "k", "l" } do
            vim.keymap.set({ "n", "i" }, "<C-" .. dir .. ">", function()
              win_nav(dir)
            end, { buffer = args.buf, desc = "Window " .. dir })
          end

          if vim.bo[args.buf].filetype == "pi-chat-prompt" then
            vim.keymap.set("i", "<C-c>", function()
              vim.api.nvim_buf_set_lines(args.buf, 0, -1, false, { "" })
              vim.api.nvim_win_set_cursor(0, { 1, 0 })
            end, { buffer = args.buf, desc = "Clear pi prompt" })
          end
        end,
      })
    end,
  },
}
