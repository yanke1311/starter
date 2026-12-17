local M = {}
local mac = vim.fn.has "mac" == 1

local function paste()
  local image = require "agentic.ui.clipboard_image"
  if image.is_supported() and image.has_image() then
    -- 同一秒内连续粘贴也要保留不同附件。
    local path = vim.fn.tempname() .. "_screenshot.png"
    local ok, err = image.save(path)
    if ok then
      vim.paste({ path }, -1)
    else
      vim.notify("截图粘贴失败 " .. tostring(err), vim.log.levels.ERROR)
    end
    return
  end
  local lines = vim.fn.getreg("+", 1, true)
  if #lines > 0 then
    vim.paste(lines, -1)
  end
end

local function cycle_focus()
  if vim.fn.pumvisible() == 1 then
    vim.api.nvim_feedkeys(vim.keycode "<C-y> ", "n", false)
    return
  end
  local widget = require("agentic.ui.widget_registry").get(vim.api.nvim_get_current_buf())
  if not widget then
    return
  end
  local wins = widget.win_nrs
  local target = wins.chat
  if vim.bo.filetype == "AgenticChat" then
    target = wins.code and vim.api.nvim_win_is_valid(wins.code) and wins.code or wins.input
  elseif vim.bo.filetype == "AgenticCode" then
    target = wins.input
  end
  if target and vim.api.nvim_win_is_valid(target) then
    vim.cmd "stopinsert"
    vim.api.nvim_set_current_win(target)
    if target == wins.input then
      vim.cmd "startinsert!"
    end
  end
end

local commands = {
  review = "审查当前 Git Diff，按严重程度列出风险和代码位置，只读不修改。",
  commit = "只根据 Git Diff 生成提交说明，不修改文件，不暂存，不执行提交或推送。",
  explain = "解释这段代码的作用、关键逻辑和潜在问题。",
  fix = "修复这段代码的问题，只做最小改动，并说明原因。",
  test = "为这段代码生成单元测试，覆盖主要分支和边界情况。",
  refactor = "重构选中代码，保持行为和对外接口不变。",
  diagnose = "结合所附 LSP 诊断分析根因并给出修复建议。",
}

-- 本地命令只展开成提示词。保留其他 ACP 命令及其补全。
local function add_commands(buf)
  local items = {}
  for _, item in ipairs(vim.b[buf].agentic_slash_commands or {}) do
    if not commands[item.word] then
      items[#items + 1] = item
    end
  end
  local names = vim.tbl_keys(commands)
  table.sort(names)
  for _, name in ipairs(names) do
    items[#items + 1] = { word = name, menu = commands[name], kind = "/", icase = 1 }
  end
  require("agentic.states").setSlashCommands(buf, items)
end

local function setup_prompt(buf)
  local widget = require("agentic.ui.widget_registry").get(buf)
  if not widget then
    return
  end
  add_commands(buf)
  if widget.local_commands then
    return
  end
  widget.local_commands = true
  local submit = widget.on_submit_input
  widget.on_submit_input = function(text)
    local name, rest = text:match "^/([%w_-]+)(.*)$"
    if commands[name] and (rest == "" or rest:match "^%s") then
      text = commands[name] .. rest
    end
    return submit(text)
  end
end

function M.setup()
  local chat = require "configs.agentic_chat"
  local acp = require("configs.cli_path").codebuddy_acp()
  require("agentic").setup {
    provider = "codebuddy",
    chat_icons = { user = "●", agent = "◆" },
    message_icons = { thinking = "⋯", finished = "✓", stopped = "■", error = "✗" },
    headers = {
      chat = chat.chat_header,
      input = chat.input_header,
      code = { title = "代码片段", suffix = "d 移除" },
      files = { title = "附件", suffix = "Enter 看图  d 移除" },
      diagnostics = { title = "诊断", suffix = "d 移除" },
      todos = { title = "任务" },
    },
    folding = { tool_calls = { threshold = 5 } },
    windows = {
      chat = {
        win_opts = {
          -- 保留 Agentic 的边栏设置，仅在聊天窗重映射折叠和工具摘要。
          winhighlight = "EndOfBuffer:,LineNr:Normal,CursorLineNr:Normal,SignColumn:Normal,CursorLineSign:Normal"
            .. ",FoldColumn:Normal,CursorLineFold:Normal,Folded:AgenticFolded,Comment:AgenticThinking",
        },
      },
      files = { win_opts = { conceallevel = 2, concealcursor = "nvic" } },
    },
    hooks = {
      on_prompt_submit = chat.begin_usage,
      on_response_complete = chat.completed,
      on_session_update = function(data)
        local session = require("agentic.session_registry").get(data.session_key)
        if not session or session.session_id ~= data.session_id then
          return
        end
        if data.update.sessionUpdate == "usage_update" then
          chat.record_usage(session, data.update)
        elseif data.update.sessionUpdate == "available_commands_update" then
          add_commands(session.widget.buf_nrs.input)
        end
      end,
    },
    acp_providers = {
      codebuddy = {
        name = "CodeBuddy",
        command = acp.command,
        args = acp.args,
        env = { CODEBUDDY_INTERNET_ENVIRONMENT = "internal", NO_COLOR = "1" },
      },
    },
    keymaps = {
      prompt = {
        submit = { { "<CR>", mode = { "n", "i" } } },
        paste_image = "<localleader>p",
        accept_completion = {},
      },
      chat = { next_heading = "]h", prev_heading = "[h" },
      widget = {
        change_thought_level = { "<localleader>t", "<leader>ct" },
        switch_model = { "<localleader>m", "<leader>cm", "<leader>cM" },
        change_mode = { { "<S-Tab>", mode = { "i", "n", "v" } }, "<leader>cp", "<leader>cP" },
      },
    },
  }
  -- 保留 Neovim 的外部修改冲突提示，避免插件全局静默重载未保存的文件。
  vim.api.nvim_clear_autocmds { group = "AgenticCleanup", event = "FileChangedShell" }
  chat.colors()
  vim.api.nvim_create_autocmd("ColorScheme", { callback = chat.colors })
  vim.api.nvim_create_autocmd("FileType", {
    pattern = "AgenticFiles",
    callback = function(event)
      chat.attach_files(event.buf)
    end,
  })
  vim.api.nvim_create_autocmd("FileType", {
    pattern = { "AgenticInput", "AgenticChat", "AgenticCode" },
    callback = function(event)
      vim.keymap.set({ "n", "i" }, "<Tab>", cycle_focus, { buffer = event.buf, desc = "切换 Agent 窗格" })
      if event.match == "AgenticChat" then
        chat.attach(event.buf)
      end
      if event.match ~= "AgenticInput" then
        return
      end
      -- 窗格以 noautocmd 打开，等插件注册完 widget 再安装本地命令。
      vim.schedule(function()
        setup_prompt(event.buf)
      end)
      vim.api.nvim_create_autocmd("BufEnter", {
        buffer = event.buf,
        callback = function()
          setup_prompt(event.buf)
          local widget = require("agentic.ui.widget_registry").get(event.buf)
          if widget then
            vim.schedule(function()
              chat.fold_thoughts(widget.buf_nrs.chat)
            end)
          end
        end,
      })
      -- Agentic 自带 @ 和 / 补全，避免 Blink 在 InsertEnter 重新接管 Tab。
      vim.b[event.buf].completion = false
      vim.keymap.set("i", "<S-CR>", "<CR>", { buffer = event.buf, desc = "提问换行" })
      local keys = mac and { "<D-v>", "<C-v>" } or { "<C-v>", "<C-S-v>", "<S-Insert>" }
      for _, key in ipairs(keys) do
        vim.keymap.set("i", key, paste, { buffer = event.buf, desc = "粘贴图片或文本" })
      end
    end,
  })
end

local function open()
  local registry = require "agentic.session_registry"
  local selection = require("agentic.ui.code_selection").get_selected_text()
  if selection then
    -- clear 会移动焦点，先在代码窗取出新选区，只替换片段，保留图片和草稿。
    registry.resolve_or_create(function(session)
      local snippets = session.code_selection
      if not snippets:is_empty() then
        snippets:clear()
      end
      snippets:add(selection)
      registry.show_session(session.session_key)
    end)
  else
    require("agentic").open { auto_add_to_context = vim.bo.buftype == "" }
  end
end

local function toggle()
  if require("agentic.ui.widget_registry").get(vim.api.nvim_get_current_buf()) then
    require("agentic").close()
  else
    open()
  end
end

local function prompt(text)
  return function()
    open()
    local session = require("agentic.session_registry").current()
    if session then
      local buf = session.widget.buf_nrs.input
      local empty = vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
      vim.api.nvim_buf_set_lines(buf, empty and 0 or -1, -1, false, { text })
    end
  end
end

local function restore_by_id()
  vim.ui.input({ prompt = "当前 Agent 的会话 ID > " }, function(id)
    if id and vim.trim(id) ~= "" then
      require("agentic").restore_session_by_id(vim.trim(id))
    end
  end)
end

function M.keys()
  local function action(name, opts)
    return function()
      require("agentic")[name](opts)
    end
  end
  local nv = { "n", "v" }
  local nvi = { "n", "v", "i" }
  local new = action "new_session"
  local keys = {
    { "<leader>cc", toggle, desc = "Agent 对话" },
    {
      "<leader>cu",
      function()
        require("configs.agentic_chat").show_usage()
      end,
      desc = "上下文与本轮 Credit",
    },
    { "<leader>cA", action "switch_provider", desc = "切换 Agent" },
    { "<leader>c1", action("switch_provider", { provider = "codebuddy" }), desc = "切换到 CodeBuddy" },
    { "<leader>c2", action("switch_provider", { provider = "codex-acp" }), desc = "切换到 Codex" },
    {
      "<leader>ck",
      function()
        require("configs.agentic_chat").stop()
      end,
      desc = "中断生成，保留会话",
    },
    { "<leader>cr", action "restore_session", desc = "恢复历史会话" },
    { "<leader>cR", restore_by_id, desc = "按 ID 恢复历史会话" },
    { "<leader>cd", action "add_current_line_diagnostics", desc = "添加当前行诊断" },
    { "<leader>cD", action "add_buffer_diagnostics", desc = "添加文件诊断" },
    { "<leader>c[", action "prev_session", desc = "上一个会话" },
    { "<leader>c]", action "next_session", desc = "下一个会话" },
    { "<leader>cw", action("rotate_layout", { "right", "bottom" }), desc = "切换 Agent 布局" },
    {
      "<leader>cz",
      function()
        require("configs.agentic_chat").zoom()
      end,
      desc = "放大或还原 Agent 窗格",
    },
    { "<leader>ch", action "select_session", desc = "选择 Agent 会话" },
    { "<leader>cn", new, desc = "新建 Agent 对话" },
    { mac and "<D-C-i>" or "<C-A-i>", toggle, mode = nvi, desc = "Agent 对话" },
    { mac and "<D-C-n>" or "<C-A-n>", new, mode = nvi, desc = "新建 Agent 对话" },
    { "<M-S-x>", prompt(commands.explain), mode = nv, desc = "解释代码" },
    { "<M-S-y>", prompt(commands.fix), mode = nv, desc = "修复代码" },
    {
      "<M-S-m>",
      prompt "为这段代码添加清晰的中文注释，不要改逻辑。",
      mode = nv,
      desc = "添加注释",
    },
    { "<M-S-t>", prompt(commands.test), mode = nv, desc = "生成测试" },
  }
  if mac then
    keys[#keys + 1] = { "<D-A-i>", toggle, mode = nvi, desc = "Agent 对话" }
    keys[#keys + 1] = { "<D-i>", open, mode = nvi, desc = "带选区或文件打开 Agent 对话" }
  end
  return keys
end

return M
