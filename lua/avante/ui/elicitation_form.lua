local Popup = require("nui.popup")
local NuiText = require("nui.text")
local Highlights = require("avante.highlights")
local Utils = require("avante.utils")
local Line = require("avante.ui.line")
local Confirm = require("avante.ui.confirm")
local Config = require("avante.config")

---@class avante.ui.ElicitationOption
---@field title string
---@field description? string
---@field value string
---@field free_form? boolean

---@class avante.ui.ElicitationField
---@field name string
---@field schema avante.acp.ElicitationPropertySchema
---@field kind "select"|"multiselect"|"text"
---@field required boolean
---@field options avante.ui.ElicitationOption[]
---@field selected integer|table<string, boolean>|nil
---@field text string
---@field custom_key? string
---@field custom_text? string
---@field custom_index? integer

---@class avante.ui.ElicitationLineMap
---@field title integer
---@field input? integer
---@field options table<integer, integer>

---@class avante.ui.ElicitationForm
---@field request avante.acp.ElicitationRequest
---@field sidebar avante.Sidebar
---@field callback fun(action: avante.acp.ElicitationAction)
---@field fields avante.ui.ElicitationField[]
---@field focus integer
---@field cursor integer
---@field error string|nil
---@field popup table|nil
---@field line_map table<integer, avante.ui.ElicitationLineMap>
---@field _lines avante.ui.Line[]
---@field _ns_id integer|nil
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

---@param schema avante.acp.ElicitationSchema
---@param name string
---@return string|nil
local function free_form_stem(schema, name)
  local prop = schema.properties[name]
  if not prop or prop.type ~= "string" or prop.enum or prop.oneOf then return nil end
  for _, suffix in ipairs({ "_other", "_custom", "__other" }) do
    if name:sub(-#suffix) == suffix then
      local stem = name:sub(1, #name - #suffix)
      if stem ~= "" and schema.properties[stem] then return stem end
    end
  end
  return nil
end

---@param parent avante.ui.ElicitationField
---@param companion avante.ui.ElicitationField
local function attach_free_form(parent, companion)
  parent.custom_key = companion.name
  parent.custom_text = companion.text
  for index, opt in ipairs(parent.options) do
    if opt.value:lower() == "other" then
      opt.free_form = true
      parent.custom_index = index
      break
    end
  end
  if not parent.custom_index then
    table.insert(parent.options, {
      value = "other",
      title = companion.schema.title or "Other...",
      description = companion.schema.description,
      free_form = true,
    })
    parent.custom_index = #parent.options
  end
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
  local by_name = {}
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
    if field.kind then
      table.insert(fields, field)
      by_name[name] = field
    end
  end

  local folded = {}
  for _, field in ipairs(fields) do
    local stem = free_form_stem(schema, field.name)
    local parent = stem and by_name[stem]
    if parent and (parent.kind == "select" or parent.kind == "multiselect") then
      attach_free_form(parent, field)
    else
      table.insert(folded, field)
    end
  end
  return folded
end

---@param field avante.ui.ElicitationField
---@return any, string|nil
local function field_value(field)
  if field.kind == "select" then
    local opt = field.options[field.selected]
    if not opt or opt.free_form then return nil end
    if field.schema.type == "boolean" then return opt.value == "true" end
    return opt.value
  end
  if field.kind == "multiselect" then
    local values = {}
    for _, opt in ipairs(field.options) do
      if not opt.free_form and field.selected[opt.value] then table.insert(values, opt.value) end
    end
    if #values == 0 then return nil end
    return values
  end
  if field.kind == "text" and field.text ~= "" then
    if field.schema.type == "number" or field.schema.type == "integer" then
      local value = tonumber(field.text)
      if value == nil then return nil, "number" end
      return value
    end
    return field.text
  end
  return nil
end

---@param field avante.ui.ElicitationField
---@return boolean
local function free_form_chosen(field)
  if not field.custom_index then return false end
  local opt = field.options[field.custom_index]
  if not opt then return false end
  if field.kind == "select" then return field.selected == field.custom_index end
  if field.kind == "multiselect" then return field.selected[opt.value] == true end
  return false
end

---@param field avante.ui.ElicitationField
---@return boolean
local function field_answered(field)
  if field.custom_key and free_form_chosen(field) and field.custom_text ~= "" then return true end
  return field_value(field) ~= nil
end

---@param field avante.ui.ElicitationField
---@return string|nil
local function field_error(field)
  local label = field.schema.title or field.name
  local _, err = field_value(field)
  if err == "number" then return "Please enter a number: " .. label end
  if field.required and not field_answered(field) then return "Please answer: " .. label end
  return nil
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
    _lines = {},
    _ns_id = nil,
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

local function input_line(text)
  if text ~= "" then return Line:new({ { "   " .. text, Highlights.THIRD_TITLE } }) end
  return Line:new({
    { "   ", Highlights.THIRD_TITLE },
    { "(press e to answer)", Highlights.SUGGESTION },
  })
end

function Form:text_line(field) return input_line(field.text) end

function Form:free_form_line(field) return input_line(field.custom_text or "") end

function Form:legend_line(field)
  local is_last = #self.fields > 0 and self.focus >= #self.fields
  return Line:new({
    { "  " },
    { "<CR>", Highlights.INLINE_HINT },
    { is_last and " submit?   " or " next   " },
    { "<Tab>/<S-Tab>", Highlights.INLINE_HINT },
    { " switch   " },
    { "d", Highlights.INLINE_HINT },
    { " decline" },
  })
end

function Form:legend_keys_line(field)
  local sections = { { "  " } }
  if field and (field.kind == "text" or field.custom_index) then
    table.insert(sections, { "e", Highlights.INLINE_HINT })
    table.insert(sections, { " edit   " })
  end
  table.insert(sections, { "<Esc>", Highlights.INLINE_HINT })
  table.insert(sections, { " cancel" })
  return Line:new(sections)
end

function Form:build_lines()
  local lines = {}
  self.line_map = {}
  local line = 1
  local function push(content)
    table.insert(lines, content)
    line = line + 1
  end
  local function push_blank() push(Line:new({ { "" } })) end

  local schema = self.request.requestedSchema or {}
  if schema.title and schema.title ~= "" then push(Line:new({ { schema.title, Highlights.REVERSED_SUBTITLE } })) end
  for _, text in ipairs(vim.split(tostring(self.request.message or ""), "\n")) do
    push(Line:new({ { text } }))
  end
  push_blank()

  local field = self.fields[self.focus]
  if field then
    self.line_map[self.focus] = { title = line, input = nil, options = {} }
    push(Line:new({
      { (field.schema.title or field.name) .. (field.required and " *" or ""), Highlights.REVERSED_SUBTITLE },
    }))
    if field.kind == "text" then
      self.line_map[self.focus].input = line
      push(self:text_line(field))
    else
      for option_index, opt in ipairs(field.options) do
        self.line_map[self.focus].options[option_index] = line
        local checked = field.kind == "select" and field.selected == option_index
          or (field.kind == "multiselect" and field.selected[opt.value])
        local bullet = field.kind == "select" and (checked and "●" or "○") or (checked and "[✓]" or "[ ]")
        local focused = option_index == self.cursor
        push(Line:new({
          { string.format("   %s %s", bullet, opt.title), focused and Highlights.BUTTON_PRIMARY_HOVER or nil },
        }))
        if opt.description and opt.description ~= "" then
          push(Line:new({ { "      " .. opt.description, Highlights.SUGGESTION } }))
        end
      end
      if field.custom_index then
        self.line_map[self.focus].input = line
        push(self:free_form_line(field))
      end
    end
    push_blank()
  end

  push(Line:new({ { self.error or "", self.error and Highlights.AVANTE_TASK_FAILED or nil } }))
  if #self.fields > 0 then
    push(Line:new({ { string.format("  Question %d/%d", self.focus, #self.fields), Highlights.AVANTE_COMMENT_FG } }))
  end
  push(self:legend_line(field))
  push(self:legend_keys_line(field))
  return lines
end

function Form:show()
  M.forms[self.sidebar] = self
  self._ns_id = vim.api.nvim_create_namespace("avante_elicitation_" .. tostring(self))
  self._lines = self:build_lines()
  local lines = vim.tbl_map(tostring, self._lines)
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
    buf_options = { filetype = "AvanteElicitation", buftype = "nofile" },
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
  self:apply_highlights()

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
  vim.api.nvim_create_autocmd("TextChangedI", {
    group = self._augroup,
    buffer = self.popup.bufnr,
    callback = function() self:sync_text() end,
  })
  vim.api.nvim_create_autocmd("InsertLeave", {
    group = self._augroup,
    buffer = self.popup.bufnr,
    callback = function()
      if self._closed or self._closing then return end
      Utils.lock_buf(self.popup.bufnr)
      self:render()
    end,
  })

  self:bind()
  self:move_cursor()
end

function Form:apply_highlights()
  local bufnr = self.popup and self.popup.bufnr
  if not bufnr or not self._ns_id then return end
  vim.api.nvim_buf_clear_namespace(bufnr, self._ns_id, 0, -1)
  for row, line in ipairs(self._lines) do
    line:set_highlights(self._ns_id, bufnr, row - 1)
  end
end

function Form:render()
  if not self.popup then return end
  self._lines = self:build_lines()
  Utils.unlock_buf(self.popup.bufnr)
  vim.api.nvim_buf_set_lines(self.popup.bufnr, 0, -1, false, vim.tbl_map(tostring, self._lines))
  Utils.lock_buf(self.popup.bufnr)
  self:apply_highlights()
  self:move_cursor()
end

function Form:move_cursor()
  local winid = self.popup and self.popup.winid
  if not winid then return end
  local field = self.fields[self.focus]
  if not field then return end
  local map = self.line_map[self.focus]
  if not map then return end
  local target
  if field.kind == "text" then
    target = map.input
  elseif field.custom_index and self.cursor == field.custom_index and map.input then
    target = map.input
  else
    target = map.options[self.cursor] or map.title
  end
  if not target then return end
  pcall(vim.api.nvim_win_set_cursor, winid, { target, 4 })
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
  map("<CR>", function() self:submit_step() end)
  map("e", function() self:edit() end)
  map("i", function() self:edit() end)
  map("a", function() self:edit() end)
  map("d", function() self:decline() end)
  vim.keymap.set("i", "<CR>", function() self:submit_step() end, { buffer = bufnr, nowait = true, silent = true })
end

function Form:move(delta)
  local field = self.fields[self.focus]
  if not field or field.kind == "text" then
    self:next_field(delta)
    return
  end
  self.error = nil
  self.cursor = math.max(1, math.min(#field.options, self.cursor + delta))
  self:render()
end

function Form:next_field(delta)
  if #self.fields == 0 then return end
  self.error = nil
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

function Form:submit_step()
  if self.popup then Utils.lock_buf(self.popup.bufnr) end
  local field = self.fields[self.focus]
  if field then
    local err = field_error(field)
    if err then
      self.error = err
      self:render()
      return
    end
  end
  self.error = nil
  if self.focus < #self.fields then
    self.focus = self.focus + 1
    self.cursor = 1
    self:render()
  else
    self:confirm_submit()
  end
end

function Form:confirm_submit()
  local form = self
  Confirm:new("Submit all answers?", function(type)
    if type == "no" then
      form:set_focus()
      return
    end
    form:accept()
  end, { container_winid = self.popup.winid, focus = true, skip_reject_prompt = true }):open()
end

function Form:edit()
  local field = self.fields[self.focus]
  local map = self.line_map[self.focus]
  if not field or not map or not map.input or not self.popup then return end
  local text
  if field.kind == "text" then
    text = field.text
  elseif field.custom_index and self.cursor == field.custom_index then
    text = field.custom_text or ""
    if field.kind == "select" then
      field.selected = field.custom_index
    elseif field.kind == "multiselect" then
      field.selected[field.options[field.custom_index].value] = true
    end
  else
    return
  end
  Utils.unlock_buf(self.popup.bufnr)
  vim.api.nvim_buf_set_lines(self.popup.bufnr, map.input - 1, map.input, false, { "   " .. text })
  vim.api.nvim_win_set_cursor(self.popup.winid, { map.input, 3 + #text })
  vim.cmd("noautocmd startinsert!")
end

function Form:sync_text()
  local field = self.fields[self.focus]
  local map = self.line_map[self.focus]
  if not field or not map or not map.input or not self.popup then return end
  local lines = vim.api.nvim_buf_get_lines(self.popup.bufnr, map.input - 1, map.input, false)
  local text = lines[1] or ""
  if text:sub(1, 3) == "   " then text = text:sub(4) end
  if field.kind == "text" then
    field.text = text
  elseif field.custom_index and self.cursor == field.custom_index then
    field.custom_text = text
  end
end

function Form:accept()
  local content = {}
  for _, field in ipairs(self.fields) do
    local value, err = field_value(field)
    if err == "number" then
      self.error = "Please enter a number: " .. (field.schema.title or field.name)
      self:render()
      return
    end
    if value ~= nil then content[field.name] = value end
    if field.custom_key and free_form_chosen(field) and field.custom_text ~= "" then
      content[field.custom_key] = field.custom_text
    end
  end

  for _, field in ipairs(self.fields) do
    if field.required and not field_answered(field) then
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
