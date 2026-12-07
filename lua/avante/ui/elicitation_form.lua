local Popup = require("nui.popup")
local NuiText = require("nui.text")
local Highlights = require("avante.highlights")
local Utils = require("avante.utils")
local PromptInput = require("avante.ui.prompt_input")
local Config = require("avante.config")

---@class avante.ui.ElicitationOption
---@field title string
---@field description? string
---@field value string

---@class avante.ui.ElicitationField
---@field name string
---@field schema avante.acp.ElicitationPropertySchema
---@field kind "select"|"multiselect"|"text"
---@field required boolean
---@field options avante.ui.ElicitationOption[]
---@field selected integer|table<string, boolean>|nil
---@field text string

---@class avante.ui.ElicitationForm
---@field request avante.acp.ElicitationRequest
---@field sidebar avante.Sidebar
---@field callback fun(action: avante.acp.ElicitationAction)
---@field fields avante.ui.ElicitationField[]
---@field focus integer
---@field cursor integer
---@field error string|nil
---@field popup table|nil
---@field line_map table<integer, {title: integer, options: table<integer, integer>}>
---@field _augroup integer|nil
---@field _closed boolean
---@field _closing boolean
local Form = {}
Form.__index = Form

---@param def { oneOf?: avante.acp.ElicitationEnumOption[], anyOf?: avante.acp.ElicitationEnumOption[], enum?: string[]}
---@return avante.ui.ElicitationOption[]
local function option_list(def)
  local options = {}
  local titled = def.oneOf or def.anyOf
  if titled then
    for _, opt in ipairs(titled) do
      table.insert(options, { value = opt.const, title = opt.title, description = opt.description })
    end
  elseif def.enum then
    for _, value in ipairs(def.enum) do
      table.insert(options, { value = value, title = value })
    end
  end
  return options
end

---@param request avante.acp.ElicitationRequest
---@return avante.ui.ElicitationField[]
local function build_fields(request)
  local schema = request.requestedSchema or {}
  local required = {}
  for _, name in ipairs(schema.required or {}) do
    required[name] = true
  end

  local names = {}
  for name in pairs(schema.properties or {}) do
    table.insert(names, name)
  end
  table.sort(names)

  local fields = {}
  for _, name in ipairs(names) do
    local prop = schema.properties[name]
    local field = {
      name = name,
      schema = prop,
      required = required[name] == true,
      options = {},
      selected = nil,
      text = "",
    }

    if prop.type == "string" and (prop.oneOf or prop.enum) then
      field.options = option_list(prop)
      if #field.options > 0 then
        field.kind = "select"
        field.selected = 1
        for index, opt in ipairs(field.options) do
          if opt.value == prop.default then
            field.selected = index
            break
          end
        end
      end
    elseif prop.type == "array" and prop.items then
      field.options = option_list(prop.items)
      if #field.options > 0 then
        field.kind = "multiselect"
        field.selected = {}
        local default = prop.default
        if type(default) == "table" then
          for _, value in ipairs(default) do
            field.selected[value] = true
          end
        end
      end
    elseif prop.type == "string" then
      field.kind = "text"
      field.text = prop.default or ""
    elseif prop.type == "boolean" then
      field.kind = "select"
      field.options = { { value = "true", title = "Yes" }, { value = "false", title = "No" } }
      field.selected = prop.default and 1 or 2
    elseif prop.type == "number" or prop.type == "integer" then
      field.kind = "text"
      field.text = prop.default and tostring(prop.default) or ""
    end
    if field.kind then table.insert(fields, field) end
  end
  return fields
end

local M = {}

---@type table<avante.Sidebar, avante.ui.ElicitationForm>
M.forms = {}

---@type table<avante.Sidebar, avante.ui.ElicitationForm[]>
M.queue = {}

---@param request avante.acp.ElicitationRequest
---@param sidebar avante.Sidebar
---@param callback fun(action: avante.acp.ElicitationAction)
function M:open(request, sidebar, callback)
  if not sidebar then
    callback({ action = "cancel" })
    return
  end

  local form = setmetatable({
    request = request,
    sidebar = sidebar,
    callback = callback,
    fields = build_fields(request),
    focus = 1,
    cursor = 1,
    error = nil,
    popup = nil,
    line_map = {},
    _augroup = nil,
    _closed = false,
    _closing = false,
  }, Form)

  if M.forms[sidebar] then
    M.queue[sidebar] = M.queue[sidebar] or {}
    table.insert(M.queue[sidebar], form)
    return
  end
  form:show()
end

function Form:show()
  M.forms[self.sidebar] = self
  local lines = self:build_lines()
  local height = #lines
  local width = 60
  local container_winid = self.sidebar.containers.result and self.sidebar.containers.result.winid
    or vim.api.nvim_get_current_win()
  local container_height = vim.api.nvim_win_get_height(container_winid)
  local container_width = vim.api.nvim_win_get_width(container_winid)

  self.popup = Popup({
    relative = { type = "win", winid = container_winid },
    position = {
      row = math.max(0, container_height - height),
      col = math.max(0, math.floor((container_width - width) / 2)),
    },
    size = { height = height, width = width },
    enter = true,
    focusable = true,
    border = {
      padding = { 0, 1 },
      text = { top = NuiText(" " .. (self.request.message or "Question") .. " ", Highlights.CONFIRM_TITLE) },
      style = { " ", " ", " ", " ", " ", " ", " ", " " },
    },
    buf_options = { filetype = "AvanteElicitation", modifiable = false, readonly = true, buftype = "nofile" },
    win_options = {
      winfixbuf = true,
      cursorline = false,
      winblend = 5,
      winhighlight = "NormalFloat:Normal,FloatBorder:Comment",
    },
  })

  self.popup:mount()
  Utils.unlock_buf(self.popup.bufnr)
  vim.api.nvim_buf_set_lines(self.popup.bufnr, 0, -1, false, lines)
  Utils.lock_buf(self.popup.bufnr)

  self._augroup = vim.api.nvim_create_augroup("AvanteElicitation_" .. tostring(self), { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = self._augroup,
    callback = function()
      if self._closed or self._closing then return end
      local popup_winid = self.popup and self.popup.winid
      if
        (popup_winid == nil or not vim.api.nvim_win_is_valid(popup_winid))
        or not vim.api.nvim_win_is_valid(container_winid)
      then
        self:cancel()
      end
    end,
  })

  self:bind()
  self:move_cursor()
end

function Form:build_lines()
  local lines = {}
  self.line_map = {}
  local line = 1
  local function push(text)
    table.insert(lines, text)
    line = line + 1
  end
  local function push_blank_line() push("") end

  local schema = self.request.requestedSchema or {}
  if schema.title and schema.title ~= "" then push(schema.title) end
  for _, text in ipairs(vim.split(tostring(self.request.message or ""), "\n")) do
    push(text)
  end
  push_blank_line()

  for field_index, field in ipairs(self.fields) do
    self.line_map[field_index] = { title = line, options = {} }
    local marker = field_index == self.focus and "▶ " or "  "
    push(marker .. (field.schema.title or field.name) .. (field.required and " *" or ""))

    if field.kind == "text" then
      push("   " .. (field.text ~= "" and field.text or "(press e to answer)"))
    else
      for option_index, opt in ipairs(field.options) do
        self.line_map[field_index].options[option_index] = line
        local checked = field.kind == "select" and field.selected == option_index
          or (field.kind == "multiselect" and field.selected[opt.value])
        local bullet = field.kind == "select" and (checked and "●" or "○") or (checked and "[x]" or "[ ]")
        local focused = field_index == self.focus and option_index == self.cursor
        push(string.format("   %s %s%s", bullet, focused and "> " or "", opt.title))
      end
    end
    push_blank_line()
  end

  push(self.error or "")
  push("  <CR> accept   e edit   d decline   <Esc> cancel")
  return lines
end

function Form:render()
  if not self.popup then return end
  local lines = self:build_lines()
  Utils.unlock_buf(self.popup.bufnr)
  vim.api.nvim_buf_set_lines(self.popup.bufnr, 0, -1, false, lines)
  Utils.lock_buf(self.popup.bufnr)
  self:move_cursor()
end

function Form:move_cursor()
  local winid = self.popup and self.popup.winid
  if not winid then return end
  local field = self.fields[self.focus]
  if not field then return end
  local map = self.line_map[self.focus]
  local line = field.kind == "text" and map.title or (map.options[self.cursor] or map.title)
  pcall(vim.api.nvim_win_set_cursor, winid, { line, 4 })
end

function Form:bind()
  local bufnr = self.popup.bufnr
  local function map(key, fn) vim.keymap.set("n", key, fn, { buffer = bufnr, nowait = true, silent = true }) end
  for _, key in ipairs(Config.mappings.cancel.normal) do
    map(key, function() self:cancel() end)
  end
  map("j", function() self:move(1) end)
  map("k", function() self:move(-1) end)
  map("<Down>", function() self:move(1) end)
  map("<Up>", function() self:move(-1) end)
  map("<Tab>", function() self:next_field(1) end)
  map("<S-Tab>", function() self:next_field(-1) end)
  map("<Space>", function() self:toggle() end)
  map("<CR>", function() self:accept() end)
  map("e", function() self:edit() end)
  map("d", function() self:decline() end)
end

function Form:move(delta)
  local field = self.fields[self.focus]
  if not field or field.kind == "text" then
    self:next_field(delta)
    return
  end
  self.cursor = math.max(1, math.min(#field.options, self.cursor + delta))
  self:render()
end

function Form:next_field(delta)
  if #self.fields == 0 then return end
  self.focus = (self.focus - 1 + delta) % #self.fields + 1
  self.cursor = 1
  self:render()
end

function Form:toggle()
  local field = self.fields[self.focus]
  if not field then return end
  if field.kind == "select" then
    field.selected = self.cursor
  elseif field.kind == "multiselect" then
    local opt = field.options[self.cursor]
    if opt then field.selected[opt.value] = not field.selected[opt.value] end
  elseif field.kind == "text" then
    self:edit()
    return
  end
  self:render()
end

function Form:edit()
  local field = self.fields[self.focus]
  if not field or field.kind ~= "text" or not self.popup then return end
  local form = self
  PromptInput:new({
    default_value = field.text,
    start_insert = true,
    close_on_submit = true,
    win_opts = {
      relative = "win",
      win = self.popup.winid,
      border = Config.windows.ask.border,
      title = { { field.schema.title or field.name, "FloatTitle" } },
    },
    submit_callback = function(value)
      field.text = value or ""
      form:render()
      form:set_focus()
    end,
    cancel_callback = function() form:set_focus() end,
  }):open()
end

function Form:accept()
  local content = {}
  for _, field in ipairs(self.fields) do
    if field.kind == "select" and field.selected then
      local value = field.options[field.selected].value
      if field.schema.type == "boolean" then
        content[field.name] = value == "true"
      else
        content[field.name] = value
      end
    elseif field.kind == "multiselect" then
      local values = vim.tbl_filter(function(opt) return field.selected[opt.value] end, field.options)
      if #values > 0 then
        local ids = {}
        for _, opt in ipairs(values) do
          table.insert(ids, opt.value)
        end
        content[field.name] = ids
      end
    elseif field.kind == "text" and field.text ~= "" then
      local value = field.text
      if field.schema.type == "number" or field.schema.type == "integer" then
        value = tonumber(value)
        if value == nil then
          self.error = "Please enter a number: " .. (field.schema.title or field.name)
          self:render()
          return
        end
      end
      content[field.name] = value
    end
  end

  for _, field in ipairs(self.fields) do
    if field.required and content[field.name] == nil then
      self.error = "Please answer: " .. (field.schema.title or field.name)
      self:render()
      return
    end
  end

  self:close({ action = "accept", content = content })
end

function Form:set_focus()
  local winid = self.popup and self.popup.winid
  if winid and vim.api.nvim_win_is_valid(winid) then vim.api.nvim_set_current_win(winid) end
end

function Form:decline() self:close({ action = "decline" }) end

function Form:cancel() self:close({ action = "cancel" }) end

function Form:close(action)
  if self._closed then return end
  self._closed = true
  self.callback(action)
  if M.forms[self.sidebar] == self then M.forms[self.sidebar] = nil end

  if self.popup then
    self._closing = true
    pcall(function() self.popup:unmount() end)
    self.popup = nil
  end

  if self._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self._augroup)
    self._augroup = nil
  end

  local queue = M.queue[self.sidebar]
  local next_form = queue and table.remove(queue, 1) or nil
  if next_form then next_form:show() end
end

---@param sidebar avante.Sidebar
function M.cancel(sidebar)
  if not sidebar then return end
  local queue = M.queue[sidebar] or {}
  M.queue[sidebar] = {}
  for _, queued in ipairs(queue) do
    queued.callback({ action = "cancel" })
  end

  local form = M.forms[sidebar]
  if form then form:cancel() end
end

function M.cancel_all()
  for sidebar, queue in pairs(M.queue) do
    for _, queued in ipairs(queue) do
      queued.callback({ action = "cancel" })
    end
    M.queue[sidebar] = {}
  end

  for _, form in pairs(M.forms) do
    form:cancel()
  end
end

return M
