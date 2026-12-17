local M = {}
local api = vim.api
local registry = require "agentic.session_registry"
local widgets = require "agentic.ui.widget_registry"

local chat_ns = vim.api.nvim_create_namespace "agentic_roles"

function M.colors()
  local light = vim.o.background == "light"
  -- 工具标题和状态共用高亮。插件默认只设置深色背景，浅色主题下会叠上深色正文。
  api.nvim_set_hl(0, "AgenticFolded", {
    fg = light and "#42536B" or "#C0CDE3",
    bg = light and "#EAEFF5" or "#2A3446",
  })
  api.nvim_set_hl(0, "AgenticThinking", { fg = light and "#53617A" or "#ADBBD4" })
  api.nvim_set_hl(0, "AgenticStatusCompleted", {
    fg = light and "#175941" or "#A5E4C2",
    bg = light and "#E5F3EB" or "#203E34",
  })
  api.nvim_set_hl(0, "AgenticStatusPending", {
    fg = light and "#534189" or "#D2C5FF",
    bg = light and "#F0ECFC" or "#393050",
  })
  api.nvim_set_hl(0, "AgenticStatusFailed", { link = "AgenticStop" })
  api.nvim_set_hl(0, "AgenticPermissionButtonAllow", { link = "AgenticAnswer" })
  api.nvim_set_hl(0, "AgenticPermissionButtonReject", { link = "AgenticStop" })
  api.nvim_set_hl(0, "AgenticPermissionButtonInactive", { link = "AgenticFolded" })
  vim.api.nvim_set_hl(0, "AgenticStop", {
    fg = light and "#982F43" or "#FFC0C3",
    bg = light and "#FCE3E5" or "#552E39",
    bold = true,
  })
  vim.api.nvim_set_hl(0, "AgenticQuestion", {
    fg = light and "#254A96" or "#B7D3FF",
    bg = light and "#E1EBFF" or "#243756",
    bold = true,
  })
  vim.api.nvim_set_hl(0, "AgenticAnswer", {
    fg = light and "#126351" or "#90E0C6",
    bg = light and "#DAF2E9" or "#193D39",
    bold = true,
  })
end

-- 只装饰新增或变动的行，保留原始 Markdown、历史回放和标题跳转。
local function decorate_chat(_, buf, _, first, _, last)
  if first == last then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, chat_ns, first, last)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, first, last, false)) do
    local label, group
    local provider = line:match "^### ◆ Agent %- (.+)$"
    if line == "## ● User" or line:match "^## ● User %- %d" then
      local time = line:match "(%d%d:%d%d):%d%d$"
      label = " ▎ 你" .. (time and "   " .. time or "")
      group = "AgenticQuestion"
    elseif provider then
      label, group = " ▎ 回答   " .. provider, "AgenticAnswer"
    elseif line:match "^### ✓ %d%d%d%d%-%d%d%-%d%d " then
      label, group = " ✓ 已完成   " .. line:sub(-8), "AgenticThinking"
    end
    if label then
      local padding = math.max(0, vim.fn.strdisplaywidth(line) - vim.fn.strdisplaywidth(label))
      vim.api.nvim_buf_set_extmark(buf, chat_ns, first + i - 1, 0, {
        virt_text = { { label .. string.rep(" ", padding), group } },
        virt_text_pos = "overlay",
        line_hl_group = group,
        priority = 250,
      })
    end
  end
end

-- winbar 回调由鼠标所在窗格定位，不能用最后活跃的后台会话。
function _G.AgenticPromptClick(id, _, button)
  if button ~= "l" then
    return
  end
  local win = vim.fn.getmousepos().winid
  local session = registry.visible_here()
  if not session or session.widget.win_nrs.input ~= win then
    return
  end
  if id == 2 then
    M.stop()
  elseif id == 1 and not session.is_generating then
    api.nvim_set_current_win(win)
    session.widget:_submit_input()
  end
end

function M.stop()
  local session = registry.current()
  if session and session.is_generating then
    session.stopped_from_ui = session.session_id
    require("agentic").stop_generation()
  end
end

function M.begin_usage(data)
  local session = registry.get(data.session_key)
  if not session or session.session_id ~= data.session_id then
    return
  end
  if session.usage_id ~= data.session_id then
    session.usage_id = data.session_id
    session.credit_requests = {}
  end
  session.turn_usage = { credits = {}, ids = {} }
end

local function credit_text(turn)
  if not turn or not next(turn.credits) then
    return nil
  end
  local total = 0
  for _, amount in pairs(turn.credits) do
    total = total + amount
  end
  return ("%.2f Credit"):format(total)
end

local function render_credit(buf, turn)
  local credit = credit_text(turn)
  if not credit or not turn.footer then
    return
  end
  local pos = api.nvim_buf_get_extmark_by_id(buf, chat_ns, turn.footer, {})
  if not pos[1] then
    return
  end
  local line = api.nvim_buf_get_lines(buf, pos[1], pos[1] + 1, false)[1]
  if line and line:match "^### ✓ %d%d%d%d%-" then
    api.nvim_buf_set_extmark(buf, chat_ns, pos[1], 0, {
      id = turn.footer,
      virt_text = { { " ✓ 已完成   " .. line:sub(-8) .. "   " .. credit, "AgenticThinking" } },
      virt_text_pos = "overlay",
      priority = 250,
    })
  end
end

function M.record_usage(session, update)
  local meta = update._meta
  if session.usage_id ~= session.session_id or not session.turn_usage or type(meta) ~= "table" then
    return
  end
  -- CodeBuddy 的 requestCredits 是每个请求的累计快照。重发覆盖原值，迟到的事件归回原轮。
  local id = meta["codebuddy.ai/requestId"]
  local credits = meta["codebuddy.ai/requestCredits"]
  if
    type(id) ~= "string"
    or id == ""
    or type(credits) ~= "table"
    or type(credits[id]) ~= "number"
    or credits[id] < 0
  then
    return
  end
  local turn = session.credit_requests[id] or session.turn_usage
  if not turn.credits[id] then
    turn.ids[#turn.ids + 1] = id
    session.credit_requests[id] = turn
  end
  turn.credits[id] = credits[id]
  render_credit(session.widget.buf_nrs.chat, turn)
end

local function context(state)
  local used, size = state:get_context_used_raw(), state:get_context_size_raw()
  if type(used) == "number" and type(size) == "number" and used >= 0 and size > 0 then
    return math.floor(100 * used / size), used, size
  end
end

function M.show_usage()
  local session = registry.current()
  if not session then
    return vim.notify "暂无 Agent 会话"
  end
  local state = session.session_state
  local percent, used, size = context(state)
  local lines = { "上下文    等待 Agent 上报" }
  if percent then
    lines = {
      ("上下文    %d%%"):format(percent),
      ("已用      %d / %d tokens"):format(used, size),
      ("剩余      %d tokens"):format(math.max(0, size - used)),
    }
  end
  if session.usage_id == session.session_id and session.turn_usage then
    local turn = session.turn_usage
    local credit = credit_text(turn)
    if credit or state:get_provider_name() == "CodeBuddy" then
      lines[#lines + 1] = "本轮      " .. (credit or "暂无 Credit 数据")
    end
    if #turn.ids > 1 then
      for index, id in ipairs(turn.ids) do
        lines[#lines + 1] = ("  请求 %d  %.2f Credit"):format(index, turn.credits[id])
      end
    end
  end
  vim.lsp.util.open_floating_preview(lines, "plaintext", {
    border = "rounded",
    title = " Agent 用量 ",
    focusable = false,
    focus = false,
  })
end

function _G.AgenticUsageClick(_, _, button)
  if button == "l" then
    M.show_usage()
  end
end

function M.completed(data)
  local session = registry.get(data.session_key)
  if not session or session.session_id ~= data.session_id then
    return
  end
  local buf = session.widget.buf_nrs.chat
  vim.schedule(function()
    M.fold_thoughts(buf)
  end)
  local stopped = session.stopped_from_ui == data.session_id
  session.stopped_from_ui = nil
  local turn = session.turn_usage
  if turn and session.usage_id == data.session_id and data.success and not stopped then
    -- Agentic 先写完成时间，再触发完成回调。只更新尾部的显示标记，不改聊天正文。
    local last = api.nvim_buf_line_count(buf) - 1
    local marks = api.nvim_buf_get_extmarks(buf, chat_ns, -1, { math.max(0, last - 4), 0 }, { limit = 1 })
    turn.footer = marks[1] and marks[1][1]
    render_credit(buf, turn)
  end
  if widgets.get(api.nvim_get_current_buf()) == session.widget then
    return
  end
  local title = session.session_state:get_provider_name() or "Agent"
  local result = stopped and "已停止" or data.success and "已完成" or "执行失败"
  vim.notify(
    ("%s · 会话 %d %s  (,ch 查看)"):format(title, data.session_key, result),
    (stopped or data.success) and vim.log.levels.INFO or vim.log.levels.WARN
  )
end

function M.input_header()
  return "%#AgenticAnswer#%1@v:lua.AgenticPromptClick@ ▶ 发送 %T%#Normal# "
    .. "%#AgenticStop#%2@v:lua.AgenticPromptClick@ ■ 停止 %T%#AgenticThinking#  ⇧Enter 换行"
end

function M.chat_header(_, state)
  if not state then
    return "对话"
  end
  local parts = {}
  for _, value in ipairs { state:get_provider_name() or "", state:get_model_name() or "", state:get_mode_name() or "" } do
    if value ~= "" then
      parts[#parts + 1] = value:gsub("%%", "%%%%")
    end
  end
  local percent = context(state)
  if percent then
    local ring = ({ "○", "◔", "◑", "◕", "●" })[math.min(5, 1 + math.floor(percent / 25))]
    local color = percent >= 80 and "%#AgenticStop#" or ""
    parts[#parts + 1] = color .. "%@v:lua.AgenticUsageClick@" .. ring .. " " .. percent .. "%%%T"
  end
  return #parts > 0 and table.concat(parts, " · ") or "对话"
end

function M.zoom()
  local session = registry.visible_here()
  if not session then
    return
  end
  local widget = session.widget
  local win = widget.win_nrs.chat
  local bottom = widget.current_position == "bottom"
  local axis = bottom and "height" or "width"
  local get = bottom and api.nvim_win_get_height or api.nvim_win_get_width
  local set = bottom and api.nvim_win_set_height or api.nvim_win_set_width
  local size = widget.original_size and widget.original_size[axis]
  widget.original_size = widget.original_size or {}
  widget.original_size[axis] = not size and get(win) or nil
  set(win, size or (bottom and vim.o.lines or vim.o.columns))
  widget.size = widget.size or {}
  widget.size[axis] = get(win)
end

local question = "^## ● User"
local answer = "^### ◆ Agent %- "
local thinking = api.nvim_create_namespace "agentic_thinking"
local tools = api.nvim_create_namespace "agentic_tool_blocks"

local function copy_answer()
  local lines = api.nvim_buf_get_lines(0, 0, -1, false)
  local first, last = nil, #lines
  local cursor = vim.fn.line "."
  for i, line in ipairs(lines) do
    if line:find(question) then
      if i > cursor then
        last = i - 1
        break
      end
      first = nil
    elseif line:find(answer) then
      first = i + 1
    end
  end
  if not first or first > last then
    return vim.notify "当前问题还没有回答"
  end
  local skip = {}
  for _, ns in ipairs { thinking, tools } do
    for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, { first - 1, 0 }, { last - 1, -1 }, { details = true })) do
      for row = mark[2], mark[4].end_row do
        skip[row + 1] = true
      end
    end
  end
  local result = {}
  for i = first, last do
    if lines[i]:find "^### ✓ " then
      break
    end
    if not skip[i] then
      result[#result + 1] = lines[i]
    end
  end
  local text = vim.trim(table.concat(result, "\n"))
  if text ~= "" then
    vim.fn.setreg('"', text)
    if vim.fn.has "clipboard" == 1 then
      vim.fn.setreg("+", text)
    end
    vim.notify "已复制回答"
  end
end

-- 复用 Agentic 的思考区间和手动折叠，避免把普通 Markdown 或工具权限按钮折进去。
function M.fold_thoughts(buf)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local widget = widgets.get(buf)
  local win = widget and widget.win_nrs.chat
  if not win or not api.nvim_win_is_valid(win) then
    return
  end
  api.nvim_win_call(win, function()
    vim.wo[win][0].foldminlines = 0
    vim.wo[win][0].foldtext = "v:lua.require'configs.agentic_chat'.foldtext()"
    local view = vim.fn.winsaveview()
    for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, thinking, 0, -1, { details = true })) do
      local first, last = mark[2] + 1, mark[4].end_row + 1
      if last < api.nvim_buf_line_count(buf) and vim.fn.foldlevel(first) == 0 then
        vim.cmd(("silent noautocmd %d,%dfold"):format(first, last))
      end
    end
    vim.fn.winrestview(view)
  end)
end

function M.foldtext()
  local label = vim.fn.getline(vim.v.foldstart):find "^⋯ " and "思考过程" or "工具输出"
  return ("  ▸ %s · %d 行   zo 展开"):format(label, vim.v.foldend - vim.v.foldstart + 1)
end

function M.attach(buf)
  local pending = false
  api.nvim_buf_attach(buf, false, {
    on_lines = function(event, buffer, tick, first, old_end, last)
      decorate_chat(event, buffer, tick, first, old_end, last)
      -- 流式输出只在追加新行且经过思考块末端时检查，等 writer 更新完 extmark。
      if pending or last <= old_end then
        return
      end
      local mark = api.nvim_buf_get_extmarks(buf, thinking, -1, 0, { limit = 1, details = true })[1]
      if mark and mark[4].end_row >= first - 1 then
        pending = true
        vim.schedule(function()
          pending = false
          M.fold_thoughts(buf)
        end)
      end
    end,
  })
  local function jump(flags)
    vim.fn.search(question, flags)
  end
  vim.keymap.set("n", "[[", function()
    jump "bW"
  end, { buffer = buf, desc = "上一条问题" })
  vim.keymap.set("n", "]]", function()
    jump "W"
  end, { buffer = buf, desc = "下一条问题" })
  vim.keymap.set("n", "Y", copy_answer, { buffer = buf, desc = "复制本轮回答" })
  api.nvim_create_autocmd("BufEnter", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        M.fold_thoughts(buf)
      end)
    end,
  })
end

local files_ns = api.nvim_create_namespace "agentic_attachments"

local function files_for(buf)
  local widget = widgets.get(buf)
  local session = widget and registry.get(widget.session_key)
  return session and session.file_list and session.file_list:get_files() or {}
end

local function png_size(path)
  local file = io.open(path, "rb")
  if not file then
    return ""
  end
  local header = file:read(24)
  file:close()
  if not header or #header < 24 or header:sub(13, 16) ~= "IHDR" then
    return ""
  end
  local function number(offset)
    local a, b, c, d = header:byte(offset, offset + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return ("  %d×%d"):format(number(17), number(21))
end

local function is_image(path)
  return path and require("agentic.utils.file_system").IMAGE_MIMES[vim.fn.fnamemodify(path, ":e"):lower()]
end

function M.attach_files(buf)
  api.nvim_buf_attach(buf, false, {
    on_lines = function()
      api.nvim_buf_clear_namespace(buf, files_ns, 0, -1)
      local index = 0
      for row, path in ipairs(files_for(buf)) do
        if is_image(path) and row <= api.nvim_buf_line_count(buf) then
          index = index + 1
          local name = vim.fs.basename(path)
          if name:match "_screenshot%.png$" or name:match "^pasted_image_" then
            name = "截图 " .. index
          end
          api.nvim_buf_set_extmark(buf, files_ns, row - 1, 0, {
            end_col = #api.nvim_buf_get_lines(buf, row - 1, row, false)[1],
            conceal = "",
            virt_text = { { "  " .. name .. png_size(path), "Directory" } },
            virt_text_pos = "inline",
          })
        end
      end
    end,
  })
  vim.keymap.set("n", "<CR>", function()
    local path = files_for(buf)[vim.fn.line "."]
    if is_image(path) then
      local _, err = vim.ui.open(path)
      if err then
        vim.notify(tostring(err), vim.log.levels.ERROR)
      end
    end
  end, { buffer = buf, desc = "在系统查看器预览图片" })
end

return M
