local M = {}
local api = vim.api
local ns = api.nvim_create_namespace "tree_hints"

local keys = {
  implementation = "i",
  root = "r",
  back = "<BS>",
  left = "h",
  right = "l",
  next_site = "]c",
  prev_site = "[c",
  definition = "<CR>",
  expand = { "<Tab>", "o" },
  preview = "p",
  switch = "s",
  jump = "c",
  close = "q",
}
M.keys = keys

local function key(lhs)
  if type(lhs) == "table" then
    return key(lhs[1]) .. "/" .. key(lhs[2])
  end
  return ({ ["<CR>"] = "Enter", ["<Tab>"] = "Tab" })[lhs] or lhs
end

local calls = {
  { key(keys.definition), "进入定义并居中", "定义" },
  { key(keys.expand), "展开或收起节点", "展开" },
  { keys.implementation, "展开或收起实现 / 对应接口", "实现" },
  { key(keys.preview), "预览调用点", "预览" },
  { key(keys.jump), "跳到调用点", "调用点" },
  { key(keys.switch), "切换上下游", "换向" },
  { keys.left .. "/" .. keys.right, "收起或回父级 / 展开或进子级", "层级" },
  { keys.root, "以当前节点为根", "设根" },
  { "Backspace", "返回上棵树及选中位置", "返回" },
  { keys.prev_site .. "/" .. keys.next_site, "预览上一处 / 下一处调用" },
  { key(keys.close), "关闭调用树", "关闭" },
  { "j/k", "下移或上移", "移动" },
  { "gro", "从代码查看下游" },
  { "grc", "从代码查看上游" },
  { "gru/grd", "从类型名查看上层 / 下层类型" },
  { "grf", "从代码回到树中继续浏览" },
}

function M.hint(types)
  local items = {}
  for i, item in ipairs(calls) do
    if i > 4 and item[3] and not (types and item[1] == keys.jump) then
      items[#items + 1] = { item[1] == "Backspace" and "BS" or item[1], item[3] }
    end
  end
  return items
end

local files = {
  { "Enter", "打开文件或展开目录", "打开" },
  { "Tab", "预览文件", "预览" },
  { "a", "新建文件或目录", "新建" },
  { "r", "重命名", "改名" },
  { "Backspace", "收起目录" },
  { "-", "上一级根目录" },
  { "Ctrl+v/x", "垂直或水平分屏" },
  { "c/x/p", "复制、剪切、粘贴" },
  { "y/Y/gy", "复制名称、相对或绝对路径" },
  { "d/D", "删除或移至废纸篓" },
  { "f/F", "过滤或清空过滤" },
  { "H", "显示或隐藏点文件" },
  { "R", "刷新" },
  { "W", "收起全部目录" },
  { "q", "关闭文件树" },
  { "g?", "完整按键列表" },
}

local function colors()
  local light = vim.o.background == "light"
  api.nvim_set_hl(0, "TreeGraphName", { fg = light and "#293952" or "#DFE7F5", bold = true })
  api.nvim_set_hl(0, "TreeGraphImpl", { fg = light and "#10614C" or "#98DFC0", bold = true })
  api.nvim_set_hl(0, "TreeHintKey", { fg = light and "#285597" or "#A7CCFF", bold = true })
  api.nvim_set_hl(0, "TreeHintText", { fg = light and "#475974" or "#C0CDE3" })
end
colors()
api.nvim_create_autocmd("ColorScheme", { callback = colors })

function M.bar()
  local width = api.nvim_win_get_width(0)
  local help = width >= 10 and " 帮助 " or ""
  local left = " "
  local remaining = width - vim.fn.strdisplaywidth(help) - 2
  local graph = vim.bo.filetype == "tracegraph"
  for i = 1, 4 do
    local item = graph and calls[i] or files[i]
    remaining = remaining - vim.fn.strdisplaywidth(item[1] .. " " .. item[3] .. "  ")
    if remaining < 0 then
      break
    end
    left = left .. "%#TreeHintKey#" .. item[1] .. "%#TreeHintText# " .. item[3] .. "  "
  end
  return left .. "%=%#TreeHintKey#?%#TreeHintText#" .. help
end

local function help()
  local graph = vim.bo.filetype == "tracegraph"
  local lines, width = {}, 0
  for i, item in ipairs(graph and calls or files) do
    lines[i] = ("  %-10s%s  "):format(item[1], item[2])
    width = math.max(width, vim.fn.strdisplaywidth(lines[i]))
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for i, item in ipairs(graph and calls or files) do
    api.nvim_buf_set_extmark(buf, ns, i - 1, 2, { end_col = 2 + #item[1], hl_group = "TreeHintKey" })
  end
  local win = api.nvim_open_win(buf, true, {
    relative = "win",
    row = 0,
    col = 0,
    width = math.min(width, vim.o.columns - 2),
    height = math.max(1, math.min(#lines, api.nvim_win_get_height(0) - 1)),
    style = "minimal",
    border = "rounded",
    title = graph and " 调用与类型 " or " 文件树 ",
    footer = " ? / q / Esc 关闭 ",
    footer_pos = "right",
  })
  local function close()
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
  end
  for _, lhs in ipairs { "?", "q", "<Esc>" } do
    vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true })
  end
  api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = vim.schedule_wrap(close) })
end

function M.attach(win)
  local buf = api.nvim_win_get_buf(win)
  vim.wo[win][0].winbar = "%{%v:lua.require'configs.tree_hints'.bar()%}"
  vim.keymap.set("n", "?", help, { buffer = buf, desc = "树视图快捷键" })
end

return M
