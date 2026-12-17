-- Local adaptation of jeff-tw-dev/tracegraph.nvim @ cfafe199b3021a51fc7b49bebe5e7cf8f2ed02b7 (MIT, see LICENSE).
local api = vim.api
local ns = api.nvim_create_namespace "tracegraph"
local M = {}
local state
local generation = 0
local modes = {
  outgoing = { label = "下游调用", reverse = "incoming", method = "callHierarchy/outgoingCalls" },
  incoming = { label = "上游调用", reverse = "outgoing", method = "callHierarchy/incomingCalls" },
  supertypes = { label = "上层类型", reverse = "subtypes", method = "typeHierarchy/supertypes", types = true },
  subtypes = { label = "下层类型", reverse = "supertypes", method = "typeHierarchy/subtypes", types = true },
}

function M.setup(opts)
  M.config = opts
end

local function current()
  if state and api.nvim_win_is_valid(state.win) then
    return state.rows[api.nvim_win_get_cursor(state.win)[1]]
  end
end

local function child(parent, item)
  local n = { item = item, parent = parent }
  local pos = item.selectionRange.start
  while parent do
    local p = parent.item.selectionRange.start
    if item.uri == parent.item.uri and pos.line == p.line and pos.character == p.character then
      n.recursive = true
      break
    end
    parent = parent.parent
  end
  return n
end

local function location(node)
  if node.ranges and #node.ranges > 0 then
    return node.call_uri, node.ranges[node.site]
  end
  return node.item.uri, node.item.selectionRange
end

local function render(focus)
  local st = state
  local mode = modes[st.direction]
  local lines, marks = {}, {}
  focus = focus or current()
  st.rows = {}
  local function append(text, group)
    local row = #lines
    local col = #lines[row]
    lines[row] = lines[row] .. text
    marks[#marks + 1] = { row - 1, col, #lines[row], group }
  end
  lines[1] = ""
  append(" " .. mode.label .. "  ", "TreeHintKey")
  append(st.root.name or st.root.item.name, "TreeGraphName")
  if #st.history > 0 then
    append("   BS 返回 · " .. #st.history, "TreeHintText")
  end
  lines[2] = ""
  local hint = M.config.hint
  local width = api.nvim_win_get_width(st.win)
  for _, pair in ipairs(hint(mode.types)) do
    if vim.fn.strdisplaywidth(lines[2] .. pair[1] .. pair[2]) + 3 > width then
      break
    end
    append(" " .. pair[1], "TreeHintKey")
    append(" " .. pair[2] .. " ", "TreeHintText")
  end
  local cursor
  local function walk(n, indent, branch)
    local item = n.item
    local icon = n.loading and "…"
      or n.recursive and "↻"
      or n.expanded and "▾"
      or n.children and #n.children == 0 and "·"
      or "▸"
    lines[#lines + 1] = ""
    st.rows[#lines] = n
    if focus == n then
      cursor = #lines
    end
    append(" " .. indent .. branch .. icon .. " ", "TreeHintText")
    if n.impl then
      append("实现 ", "TreeGraphImpl")
    end
    append(n.name or item.name, n.recursive and "WarningMsg" or "TreeGraphName")
    if n.ranges and #n.ranges > 1 then
      append(("  %d/%d"):format(n.site, #n.ranges), "TreeHintKey")
    end
    if n.expanded then
      append("  (" .. #n.expanded .. ")", "TreeHintText")
    end
    local uri, range = location(n)
    local path = vim.fn.fnamemodify(vim.uri_to_fname(uri), ":t")
    local loc = path .. ":" .. (range.start.line + 1)
    local gap = width - vim.fn.strdisplaywidth(lines[#lines] .. loc) - 1
    append(string.rep(" ", math.max(2, gap)) .. loc, "TreeHintText")
    if n.expanded then
      local prefix = indent .. (branch == "" and "" or branch == "├─" and "│ " or "  ")
      for i, c in ipairs(n.expanded) do
        walk(c, prefix, i == #n.expanded and "└─" or "├─")
      end
    end
  end
  walk(st.root, "", "")
  vim.bo[st.buf].modifiable = true
  api.nvim_buf_set_lines(st.buf, 0, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  api.nvim_buf_clear_namespace(st.buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(st.buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
  api.nvim_win_set_cursor(st.win, { cursor or 3, 0 })
end

local function params(item)
  return { textDocument = { uri = item.uri }, position = item.selectionRange.start }
end

-- 实现查询只返回 Location。等用户继续展开时再准备该方法，避免对每个实现都发请求。
local function implementations(n, result)
  local children, seen = {}, {}
  if result.uri or result.targetUri then
    result = { result }
  end
  for _, entry in ipairs(vim.lsp.util.locations_to_items(result, state.client.offset_encoding)) do
    local loc = entry.user_data
    local uri = loc.uri or loc.targetUri
    local range = loc.targetSelectionRange or loc.range
    local id = uri .. ":" .. range.start.line .. ":" .. range.start.character
    if not seen[id] then
      seen[id] = true
      local name = entry.text:sub(entry.col, entry.end_col - 1)
      if name == "" or name:find "%s" then
        name = n.item.name
      end
      local receiver = entry.text:match "^%s*func%s*%([^)]-([%w_]+)%)%s*"
      local c = child(n, { uri = uri, selectionRange = range, name = name })
      c.name = receiver and receiver .. "." .. name or name
      c.impl = true
      children[#children + 1] = c
    end
  end
  return children
end

local function expand(n, impl)
  if n.recursive or n.loading then
    return
  end
  if impl and not state.client:supports_method("textDocument/implementation", state.source) then
    vim.notify(state.client.name .. " 未提供实现查询，可用 Enter 进入定义", vim.log.levels.INFO)
    return
  end
  local field = impl and "implementations" or "children"
  if n[field] then
    if #n[field] > 0 then
      n.expanded = n[field]
    end
    render(n)
    return
  end
  local st = state
  local mode = modes[st.direction]
  n.loading = true
  render(n)
  local function fail(msg)
    n.loading = false
    render()
    vim.notify("调用树 · " .. msg, vim.log.levels.WARN)
  end
  local function request(method, args, done)
    local sent = st.client:request(method, args, function(err, result)
      if state ~= st or not api.nvim_win_is_valid(st.win) then
        return
      end
      if err then
        return fail(err.message)
      end
      done(result or {})
    end, st.source)
    if sent == false then
      fail "语言服务器已退出"
    end
  end
  local function finish(result)
    n.loading = false
    local children = {}
    if impl then
      children = implementations(n, result)
    else
      for _, call in ipairs(result) do
        local c = child(n, call.from or call.to or call)
        c.ranges = call.fromRanges
        c.site = 1
        c.call_uri = call.from and c.item.uri or n.item.uri
        children[#children + 1] = c
      end
    end
    table.sort(children, function(a, b)
      return (a.name or a.item.name) < (b.name or b.item.name)
    end)
    n[field] = children
    if #children > 0 then
      n.expanded = children
    elseif impl then
      vim.notify "未找到实现或对应接口"
    end
    render()
  end
  if impl then
    request("textDocument/implementation", params(n.item), finish)
  elseif n.impl and not n.prepared then
    local prepare = mode.types and "textDocument/prepareTypeHierarchy" or "textDocument/prepareCallHierarchy"
    request(prepare, params(n.item), function(items)
      if not items[1] then
        return fail "该实现无法继续展开"
      end
      n.item = items[1]
      n.prepared = true
      request(mode.method, { item = n.item }, finish)
    end)
  else
    request(mode.method, { item = n.item }, finish)
  end
end

local function preview(n)
  if state.preview and api.nvim_win_is_valid(state.preview) then
    api.nvim_win_close(state.preview, true)
  end
  local uri, range = location(n)
  local bufnr = vim.uri_to_bufnr(uri)
  vim.fn.bufload(bufnr)

  local pv = { context = 7, max_width = 100, border = "rounded" }
  local total = vim.api.nvim_buf_line_count(bufnr)
  local center = range.start.line
  local first = math.max(0, center - pv.context)
  local last = math.min(total, center + pv.context + 1)

  local src_lines = vim.api.nvim_buf_get_lines(bufnr, first, last, false)
  if #src_lines == 0 or center >= total then
    return
  end
  local float_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(float_buf, 0, -1, false, src_lines)
  vim.bo[float_buf].filetype = vim.bo[bufnr].filetype
  vim.bo[float_buf].bufhidden = "wipe"

  local width = math.min(pv.max_width, math.max(40, vim.o.columns - 20))
  local float_win = vim.api.nvim_open_win(float_buf, false, {
    relative = "cursor",
    row = 1,
    col = 2,
    width = width,
    height = #src_lines,
    style = "minimal",
    border = pv.border,
    title = (" %s:%d "):format(vim.fn.fnamemodify(vim.uri_to_fname(uri), ":t"), range.start.line + 1),
  })
  state.preview = float_win
  vim.api.nvim_buf_clear_namespace(float_buf, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(float_buf, ns, center - first, 0, {
    end_row = center - first + 1,
    hl_group = "Visual",
    hl_eol = true,
  })
  -- close on cursor move or leaving the panel
  vim.api.nvim_create_autocmd({ "CursorMoved", "BufLeave" }, {
    buffer = state.buf,
    once = true,
    callback = function()
      if vim.api.nvim_win_is_valid(float_win) then
        vim.api.nvim_win_close(float_win, true)
      end
    end,
  })
end

local function jump(n, site)
  local uri, range = location(n)
  if not site then
    uri, range = n.item.uri, n.item.selectionRange
  end
  if not api.nvim_win_is_valid(state.prev_win) then
    vim.cmd "leftabove vnew"
    state.prev_win = api.nvim_get_current_win()
  else
    api.nvim_set_current_win(state.prev_win)
  end
  if vim.lsp.util.show_document({ uri = uri, range = range }, state.client.offset_encoding, { focus = true }) then
    vim.cmd "normal! zz"
  end
end

local function reroot(n, direction)
  local st = state
  table.insert(st.history, { root = st.root, direction = st.direction, focus = current() })
  st.direction = direction
  st.root = child(nil, n.item)
  st.root.impl = n.impl
  st.root.name = n.name
  st.root.prepared = n.prepared
  expand(st.root)
end

local function back()
  local old = table.remove(state.history)
  if old then
    state.root, state.direction = old.root, old.direction
    render(old.focus)
  end
end

local function toggle(n, impl)
  if n.expanded and (not impl or n.expanded == n.implementations) then
    n.expanded = nil
    render(n)
  else
    expand(n, impl)
  end
end

local function cycle(n, delta)
  if not n.ranges or #n.ranges < 2 then
    return
  end
  n.site = (n.site - 1 + delta) % #n.ranges + 1
  render(n)
  preview(n)
end

function M.close()
  if state and api.nvim_win_is_valid(state.win) then
    api.nvim_win_close(state.win, true)
  end
end

function M.focus()
  if state and api.nvim_win_is_valid(state.win) then
    api.nvim_set_current_win(state.win)
  else
    vim.notify "请先用 gro / grc 打开调用树，或用 gru / grd 打开类型树"
  end
end

local function bind(buf)
  local keys = M.config.keys
  local function map(lhs, fn)
    for _, key in ipairs(type(lhs) == "table" and lhs or { lhs }) do
      vim.keymap.set("n", key, function()
        local n = current()
        if n then
          fn(n)
        end
      end, { buffer = buf, nowait = true })
    end
  end
  map(keys.expand, function(n)
    toggle(n, false)
  end)
  map(keys.implementation, function(n)
    toggle(n, true)
  end)
  map(keys.left, function(n)
    if n.expanded then
      n.expanded = nil
      render(n)
    elseif n.parent then
      render(n.parent)
    end
  end)
  map(keys.right, function(n)
    if n.expanded then
      render(n.expanded[1])
    else
      expand(n, false)
    end
  end)
  map(keys.root, function(n)
    reroot(n, state.direction)
  end)
  map(keys.jump, function(n)
    jump(n, true)
  end)
  map(keys.definition, function(n)
    jump(n, false)
  end)
  map(keys.preview, preview)
  map(keys.next_site, function(n)
    cycle(n, 1)
  end)
  map(keys.prev_site, function(n)
    cycle(n, -1)
  end)
  vim.keymap.set("n", keys.switch, function()
    reroot(state.root, modes[state.direction].reverse)
  end, { buffer = buf })
  vim.keymap.set("n", keys.back, back, { buffer = buf })
  vim.keymap.set("n", keys.close, M.close, { buffer = buf, nowait = true })
end

function M.open_from_item(item, direction, client, source)
  M.close()
  local prev = api.nvim_get_current_win()
  vim.cmd "botright vsplit"
  local win = api.nvim_get_current_win()
  api.nvim_win_set_width(win, math.min(60, math.floor(vim.o.columns * 0.45)))
  local buf = api.nvim_create_buf(false, true)
  api.nvim_win_set_buf(win, buf)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "tracegraph"
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].cursorline = true
  vim.wo[win].winfixwidth = true
  vim.wo[win].wrap = false
  state = {
    buf = buf,
    win = win,
    prev_win = prev,
    direction = direction,
    client = client,
    source = source,
    rows = {},
    history = {},
    root = child(nil, item),
  }
  bind(buf)
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      if state and state.buf == buf then
        state = nil
      end
    end,
  })
  api.nvim_create_autocmd("WinResized", {
    group = api.nvim_create_augroup("TracegraphResize", { clear = true }),
    callback = function()
      if state and state.buf == buf and vim.tbl_contains(vim.v.event.windows, win) then
        render()
      end
    end,
  })
  expand(state.root)
end

function M.open(direction)
  local source = api.nvim_get_current_buf()
  local win = api.nvim_get_current_win()
  local method = modes[direction].types and "textDocument/prepareTypeHierarchy" or "textDocument/prepareCallHierarchy"
  local client = vim.lsp.get_clients({ bufnr = source, method = method })[1]
  if not client then
    return vim.notify("当前语言服务器不支持" .. modes[direction].label, vim.log.levels.WARN)
  end
  generation = generation + 1
  local token = generation
  client:request(method, vim.lsp.util.make_position_params(win, client.offset_encoding), function(err, result)
    if token ~= generation or api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= source then
      return
    end
    if err or not result or not result[1] then
      return vim.notify(
        err and err.message or "请将光标放在" .. (modes[direction].types and "类型名" or "函数名") .. "上",
        vim.log.levels.WARN
      )
    end
    M.open_from_item(result[1], direction, client, source)
  end, source)
end

return M
