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

---@class avante.ui.ElicitationConfirmMap
---@field buttons integer

---@class avante.ui.ElicitationForm
---@field request avante.acp.ElicitationRequest
---@field sidebar avante.Sidebar
---@field callback fun(action: avante.acp.ElicitationAction)
---@field fields avante.ui.ElicitationField[]
---@field focus integer
---@field cursor integer
---@field error string|nil
---@field confirming boolean
---@field confirm_focus integer
---@field style "inline"|"popup"
---@field view avante.ui.ElicitationPopupView|avante.ui.ElicitationInlineView
---@field line_map table<integer, avante.ui.ElicitationLineMap>
---@field confirm_map avante.ui.ElicitationConfirmMap|nil
---@field _lines avante.ui.Line[]
---@field _closed boolean
---@field summary avante.ui.Line[]|nil
local Form = {}
Form.__index = Form

---@class avante.ui.ElicitationPopupView
---@field form avante.ui.ElicitationForm
---@field popup NuiPopup|nil
---@field _ns_id integer|nil
---@field _augroup integer|nil
---@field _closing boolean
local PopupView = {}
PopupView.__index = PopupView

---@class avante.ui.ElicitationInlineView
---@field form avante.ui.ElicitationForm
---@field keys table<integer, string[]>
---@field autocmds table<integer, integer>
local InlineView = {}
InlineView.__index = InlineView

---@param def { oneOf?: avante.acp.ElicitationEnumOption[], anyOf?: avante.acp.ElicitationEnumOption[], enum?: string[] }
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

---@param field avante.ui.ElicitationField
---@return string
local function answer_text(field)
  if field.kind == "select" then
    if field.custom_index and field.selected == field.custom_index then return field.custom_text or "" end
    local opt = field.options[field.selected]
    if not opt then return "" end
    if field.schema.type == "boolean" then return opt.value == "true" and "Yes" or "No" end
    return opt.title or opt.value
  end
  if field.kind == "multiselect" then
    local titles = {}
    for _, opt in ipairs(field.options) do
      if not opt.free_form and field.selected[opt.value] then table.insert(titles, opt.title or opt.value) end
    end
    if field.custom_key and field.custom_text ~= "" then table.insert(titles, field.custom_text) end
    return table.concat(titles, ", ")
  end
  if field.kind == "text" then return field.text end
  return ""
end

---@param fields avante.ui.ElicitationField[]
---@return avante.ui.Line[]
local function summary_lines(fields)
  local lines = { Line:new({ { "# Questions" } }), Line:new({ { "" } }) }
  for index, field in ipairs(fields) do
    table.insert(lines, Line:new({ { string.format("## %d. %s", index, field.schema.title or field.name) } }))
    table.insert(lines, Line:new({ { answer_text(field) } }))
    table.insert(lines, Line:new({ { "" } }))
  end
  return lines
end

local M = {}

---@type table<avante.Sidebar, avante.ui.ElicitationForm>
M.forms = {}

---@type table<avante.Sidebar, avante.ui.ElicitationForm[]>
M.queue = {}

---@param request avante.acp.ElicitationRequest
---@param sidebar avante.Sidebar
---@param callback fun(action: avante.acp.ElicitationAction)
---@param style "inline"|"popup"
---@return avante.ui.ElicitationForm
function Form:new(request, sidebar, callback, style)
  local form = setmetatable({
    request = request,
    sidebar = sidebar,
    callback = callback,
    fields = build_fields(request),
    focus = 1,
    cursor = 1,
    error = nil,
    confirming = false,
    confirm_focus = 1,
    style = style,
    line_map = {},
    confirm_map = nil,
    _lines = {},
    _closed = false,
    summary = nil,
  }, Form)
  form.view = (style == "popup" and PopupView or InlineView):new(form)
  return form
end

function Form:show()
  M.forms[self.sidebar] = self
  self.view:show()
end

function Form:render() self.view:render() end

function Form:edit() self.view:edit() end

function Form:sync_text() self.view:sync_text() end

function Form:move_cursor() self.view:move_cursor() end

function Form:bufnr() return self.view:bufnr() end

function Form:winid() return self.view:winid() end

function Form:set_focus() self.view:focus() end

function Form:text_line(field)
  if field.text ~= "" then return Line:new({ { "   " .. field.text, Highlights.THIRD_TITLE } }) end
  return Line:new({
    { "   ", Highlights.THIRD_TITLE },
    { "(press e to answer)", Highlights.SUGGESTION },
  })
end

function Form:free_form_line(field)
  local text = field.custom_text or ""
  if text ~= "" then return Line:new({ { "   " .. text, Highlights.THIRD_TITLE } }) end
  return Line:new({
    { "   ", Highlights.THIRD_TITLE },
    { "(press e to answer)", Highlights.SUGGESTION },
  })
end

function Form:legend_line()
  if self.confirming then
    return Line:new({
      { "  " },
      { "<Left>/<Right>", Highlights.INLINE_HINT },
      { " switch   " },
      { "<CR>", Highlights.INLINE_HINT },
      { " select   " },
      { "y/n/c", Highlights.INLINE_HINT },
      { " yes/no/cancel" },
    })
  end
  local is_last = #self.fields > 0 and self.focus >= #self.fields
  return Line:new({
    { "  " },
    { "<CR>", Highlights.INLINE_HINT },
    { is_last and " submit?   " or " next   " },
    { "<Left>/<Right>/h/l", Highlights.INLINE_HINT },
    { " switch   " },
    { "<Up>/<Down>", Highlights.INLINE_HINT },
    { " select   " },
    { "d", Highlights.INLINE_HINT },
    { " decline" },
  })
end

function Form:legend_keys_line()
  local field = self.fields[self.focus]
  local sections = { { "  " } }
  if not self.confirming and field and (field.kind == "text" or field.custom_index) then
    table.insert(sections, { "e", Highlights.INLINE_HINT })
    table.insert(sections, { " edit   " })
  end
  table.insert(sections, { "<Esc>", Highlights.INLINE_HINT })
  table.insert(sections, { " cancel" })
  return Line:new(sections)
end

function Form:confirm_buttons_line()
  local focus = self.confirm_focus
  return Line:new({
    { "  " },
    { " [Y]es ", function() return focus == 1 and Highlights.BUTTON_DEFAULT_HOVER or Highlights.BUTTON_DEFAULT end },
    { "   " },
    { " [N]o ", function() return focus == 2 and Highlights.BUTTON_DEFAULT_HOVER or Highlights.BUTTON_DEFAULT end },
    { "   " },
    {
      " [C]ancel ",
      function() return focus == 3 and Highlights.BUTTON_DEFAULT_HOVER or Highlights.BUTTON_DEFAULT end,
    },
  })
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

  if self.confirming then
    for _, field in ipairs(self.fields) do
      push(Line:new({
        {
          (field.schema.title or field.name) .. (field.required and " *" or "") .. ": ",
          Highlights.REVERSED_SUBTITLE,
        },
        { answer_text(field) },
      }))
    end
    push_blank()
    self.confirm_map = { buttons = line }
    push(self:confirm_buttons_line())
  else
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
  end

  push(Line:new({ { self.error or "", self.error and Highlights.AVANTE_TASK_FAILED or nil } }))
  if self.confirming then
    push(Line:new({ { "  Review", Highlights.AVANTE_COMMENT_FG } }))
  elseif #self.fields > 0 then
    push(Line:new({ { string.format("  Question %d/%d", self.focus, #self.fields), Highlights.AVANTE_COMMENT_FG } }))
  end
  push(self:legend_line())
  push(self:legend_keys_line())
  return lines
end

function Form:move(delta)
  if self.confirming then
    self:move_confirm(delta)
    return
  end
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
  if self.confirming then
    self:move_confirm(delta)
    return
  end
  self.error = nil
  self.focus = (self.focus - 1 + delta) % #self.fields + 1
  self.cursor = 1
  self:render()
end

function Form:move_confirm(delta)
  if not self.confirming then return end
  self.confirm_focus = (self.confirm_focus - 1 + delta) % 3 + 1
  self:render()
end

function Form:toggle()
  if self.confirming then return end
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
  if self.confirming then
    self:confirm_select()
    return
  end
  if self:bufnr() then Utils.lock_buf(self:bufnr()) end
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
  if self.style == "popup" then
    local form = self
    Confirm:new("Submit all answers?", function(type)
      if type == "no" then
        form:back_to_first()
      else
        form:accept()
      end
    end, { container_winid = self.view:winid(), focus = true, skip_reject_prompt = true }):open()
    return
  end
  self.confirming = true
  self.confirm_focus = 1
  self.error = nil
  self:render()
end

function Form:back_to_first()
  self.confirming = false
  self.focus = 1
  self.cursor = 1
  self.error = nil
  self:render()
  self.view:focus()
end

function Form:confirm_select()
  if self.confirm_focus == 1 then
    self:accept()
  elseif self.confirm_focus == 2 then
    self:back_to_first()
  else
    self:cancel()
  end
end

function Form:confirm_yes()
  if self.confirming then self:accept() end
end

function Form:confirm_no()
  if self.confirming then self:back_to_first() end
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

function Form:decline() self:close({ action = "decline" }) end

function Form:cancel() self:close({ action = "cancel" }) end

function Form:close(action)
  if self._closed then return end
  self._closed = true
  self.summary = action.action == "accept" and summary_lines(self.fields) or nil
  if M.forms[self.sidebar] == self then M.forms[self.sidebar] = nil end
  self.view:close()
  self.callback(action)

  local queue = M.queue[self.sidebar]
  local next_form = queue and table.remove(queue, 1) or nil
  if next_form then next_form:show() end
end

---@param request avante.acp.ElicitationRequest
---@param sidebar avante.Sidebar
---@param callback fun(action: avante.acp.ElicitationAction)
function M:open(request, sidebar, callback)
  if not sidebar then
    callback({ action = "cancel" })
    return
  end

  local style = "inline"
  if Config.behaviour and Config.behaviour.elicitation_ui_style == "popup" then style = "popup" end
  local form = Form:new(request, sidebar, callback, style)

  if M.forms[sidebar] then
    M.queue[sidebar] = M.queue[sidebar] or {}
    table.insert(M.queue[sidebar], form)
    return
  end
  form:show()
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

-- ---------------------------------------------------------------------------
-- Popup view
-- ---------------------------------------------------------------------------

---@param form avante.ui.ElicitationForm
---@return avante.ui.ElicitationPopupView
function PopupView:new(form)
  return setmetatable({ form = form, popup = nil, _ns_id = nil, _augroup = nil, _closing = false }, PopupView)
end

function PopupView:bufnr() return self.popup and self.popup.bufnr or nil end

function PopupView:winid() return self.popup and self.popup.winid or nil end

function PopupView:show()
  local form = self.form
  self._ns_id = vim.api.nvim_create_namespace("avante_elicitation_" .. tostring(form))
  local lines = vim.tbl_map(tostring, form:build_lines())
  local height = #lines
  local width = 60
  local container_winid = form.sidebar.containers.result and form.sidebar.containers.result.winid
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
      text = { top = NuiText(" " .. (form.request.message or "Question") .. " ", Highlights.CONFIRM_TITLE) },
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

  self._augroup = vim.api.nvim_create_augroup("AvanteElicitation_" .. tostring(form), { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = self._augroup,
    callback = function()
      if form._closed or self._closing then return end
      local popup_winid = self.popup and self.popup.winid
      if
        (popup_winid == nil or not vim.api.nvim_win_is_valid(popup_winid))
        or not vim.api.nvim_win_is_valid(container_winid)
      then
        form:cancel()
      end
    end,
  })
  vim.api.nvim_create_autocmd("TextChangedI", {
    group = self._augroup,
    buffer = self.popup.bufnr,
    callback = function() form:sync_text() end,
  })
  vim.api.nvim_create_autocmd("InsertLeave", {
    group = self._augroup,
    buffer = self.popup.bufnr,
    callback = function()
      if form._closed or self._closing then return end
      Utils.lock_buf(self.popup.bufnr)
      form:render()
    end,
  })

  self:bind()
  self:render()
end

function PopupView:render()
  local form = self.form
  if not self.popup then return end
  form._lines = form:build_lines()
  Utils.unlock_buf(self.popup.bufnr)
  vim.api.nvim_buf_set_lines(self.popup.bufnr, 0, -1, false, vim.tbl_map(tostring, form._lines))
  Utils.lock_buf(self.popup.bufnr)
  vim.api.nvim_buf_clear_namespace(self.popup.bufnr, self._ns_id, 0, -1)
  for row, line in ipairs(form._lines) do
    line:set_highlights(self._ns_id, self.popup.bufnr, row - 1)
  end
  self:move_cursor()
end

function PopupView:bind()
  local form = self.form
  local bufnr = self.popup.bufnr
  local function map(mode, key, fn) vim.keymap.set(mode, key, fn, { buffer = bufnr, nowait = true, silent = true }) end
  for _, key in ipairs(Config.mappings.cancel.normal) do
    map("n", key, function() form:cancel() end)
  end
  map("n", "<Left>", function() form:next_field(-1) end)
  map("n", "h", function() form:next_field(-1) end)
  map("n", "<Right>", function() form:next_field(1) end)
  map("n", "l", function() form:next_field(1) end)
  map("n", "j", function() form:move(1) end)
  map("n", "k", function() form:move(-1) end)
  map("n", "<Down>", function() form:move(1) end)
  map("n", "<Up>", function() form:move(-1) end)
  map("n", "<Space>", function() form:toggle() end)
  map("n", "<CR>", function() form:submit_step() end)
  map("n", "e", function() form:edit() end)
  map("n", "i", function() form:edit() end)
  map("n", "a", function() form:edit() end)
  map("n", "d", function() form:decline() end)
  map("n", "y", function() form:confirm_yes() end)
  map("n", "n", function() form:confirm_no() end)
  map("n", "c", function()
    if form.confirming then form:cancel() end
  end)
  map("i", "<CR>", function() form:submit_step() end)
end

function PopupView:edit()
  local form = self.form
  local field = form.fields[form.focus]
  local map = form.line_map[form.focus]
  if not field or not map or not map.input or not self.popup then return end
  local text
  if field.kind == "text" then
    text = field.text
  elseif field.custom_index and form.cursor == field.custom_index then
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

function PopupView:sync_text()
  local form = self.form
  local field = form.fields[form.focus]
  local map = form.line_map[form.focus]
  if not field or not map or not map.input or not self.popup then return end
  local lines = vim.api.nvim_buf_get_lines(self.popup.bufnr, map.input - 1, map.input, false)
  local text = lines[1] or ""
  if text:sub(1, 3) == "   " then text = text:sub(4) end
  if field.kind == "text" then
    field.text = text
  elseif field.custom_index and form.cursor == field.custom_index then
    field.custom_text = text
  end
end

function PopupView:move_cursor()
  local form = self.form
  local winid = self.popup and self.popup.winid
  if not winid then return end
  if form.confirming then
    local map = form.confirm_map
    if not map or not map.buttons then return end
    local pos = form:confirm_buttons_line():get_section_pos(form.confirm_focus * 2, 0)
    pcall(vim.api.nvim_win_set_cursor, winid, { map.buttons, pos[1] })
    return
  end
  local field = form.fields[form.focus]
  if not field then return end
  local map = form.line_map[form.focus]
  if not map then return end
  local target
  if field.kind == "text" then
    target = map.input
  elseif field.custom_index and form.cursor == field.custom_index and map.input then
    target = map.input
  else
    target = map.options[form.cursor] or map.title
  end
  if not target then return end
  pcall(vim.api.nvim_win_set_cursor, winid, { target, 4 })
end

function PopupView:focus()
  local winid = self.popup and self.popup.winid
  if winid and vim.api.nvim_win_is_valid(winid) then vim.api.nvim_set_current_win(winid) end
end

function PopupView:close()
  if self.popup then
    self._closing = true
    pcall(function() self.popup:unmount() end)
    self.popup = nil
  end
  if self._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self._augroup)
    self._augroup = nil
  end
end

-- ---------------------------------------------------------------------------
-- Inline view
-- ---------------------------------------------------------------------------

---@param form avante.ui.ElicitationForm
---@return avante.ui.ElicitationInlineView
function InlineView:new(form) return setmetatable({ form = form, keys = {}, autocmds = {} }, InlineView) end

function InlineView:bufnr()
  local result = self.form.sidebar.containers.result
  return result and result.bufnr or nil
end

function InlineView:winid()
  local result = self.form.sidebar.containers.result
  return result and result.winid or nil
end

function InlineView:show()
  local form = self.form
  form._lines = form:build_lines()
  form.sidebar.elicitation_lines = form._lines
  self:bind()
  form.sidebar:update_content("", { scroll = true })
  self:move_cursor()
end

function InlineView:render()
  local form = self.form
  form._lines = form:build_lines()
  form.sidebar.elicitation_lines = form._lines
  form.sidebar:update_content("")
  self:move_cursor()
end

function InlineView:bind()
  local form = self.form
  local bufnr = self:bufnr()
  if not bufnr then return end
  self.keys = {}
  local function map(mode, key, fn)
    vim.keymap.set(mode, key, fn, { buffer = bufnr, nowait = true, silent = true })
    table.insert(self.keys, { mode, key })
  end
  for _, key in ipairs(Config.mappings.cancel.normal) do
    map("n", key, function() form:cancel() end)
  end
  map("n", "<Left>", function() form:next_field(-1) end)
  map("n", "h", function() form:next_field(-1) end)
  map("n", "<Right>", function() form:next_field(1) end)
  map("n", "l", function() form:next_field(1) end)
  map("n", "j", function() form:move(1) end)
  map("n", "k", function() form:move(-1) end)
  map("n", "<Down>", function() form:move(1) end)
  map("n", "<Up>", function() form:move(-1) end)
  map("n", "<Space>", function() form:toggle() end)
  map("n", "<CR>", function() form:submit_step() end)
  map("n", "e", function() form:edit() end)
  map("n", "i", function() form:edit() end)
  map("n", "a", function() form:edit() end)
  map("n", "d", function() form:decline() end)
  map("n", "y", function() form:confirm_yes() end)
  map("n", "n", function() form:confirm_no() end)
  map("n", "c", function()
    if form.confirming then form:cancel() end
  end)
  map("i", "<CR>", function() form:submit_step() end)

  self.autocmds = {}
  local function autocmd(event, callback)
    local id = vim.api.nvim_create_autocmd(event, { buffer = bufnr, callback = callback })
    table.insert(self.autocmds, id)
  end
  autocmd("TextChangedI", function() form:sync_text() end)
  autocmd("InsertLeave", function()
    if form._closed then return end
    Utils.lock_buf(bufnr)
    form:render()
  end)
end

function InlineView:unbind()
  local bufnr = self:bufnr()
  if bufnr then
    for _, item in ipairs(self.keys) do
      pcall(vim.keymap.del, item[1], item[2], { buffer = bufnr })
    end
  end
  self.keys = {}
  for _, id in ipairs(self.autocmds) do
    pcall(vim.api.nvim_del_autocmd, id)
  end
  self.autocmds = {}
end

function InlineView:edit()
  local form = self.form
  local bufnr = self:bufnr()
  local winid = self:winid()
  if not bufnr or not winid then return end
  local field = form.fields[form.focus]
  local map = form.line_map[form.focus]
  if not field or not map or not map.input then return end
  local text
  if field.kind == "text" then
    text = field.text
  elseif field.custom_index and form.cursor == field.custom_index then
    text = field.custom_text or ""
    if field.kind == "select" then
      field.selected = field.custom_index
    elseif field.kind == "multiselect" then
      field.selected[field.options[field.custom_index].value] = true
    end
  else
    return
  end
  local row = form.sidebar.elicitation_start + map.input - 1
  pcall(vim.api.nvim_set_current_win, winid)
  Utils.unlock_buf(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, row - 1, row, false, { "   " .. text })
  vim.api.nvim_win_set_cursor(winid, { row, 3 + #text })
  vim.cmd("noautocmd startinsert!")
end

function InlineView:sync_text()
  local form = self.form
  local bufnr = self:bufnr()
  if not bufnr then return end
  local field = form.fields[form.focus]
  local map = form.line_map[form.focus]
  if not field or not map or not map.input then return end
  local row = form.sidebar.elicitation_start + map.input
  local lines = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)
  local text = lines[1] or ""
  if text:sub(1, 3) == "   " then text = text:sub(4) end
  if field.kind == "text" then
    field.text = text
  elseif field.custom_index and form.cursor == field.custom_index then
    field.custom_text = text
  end
end

function InlineView:move_cursor()
  local form = self.form
  local winid = self:winid()
  local start = form.sidebar.elicitation_start
  if not winid or not start then return end
  if form.confirming then
    local map = form.confirm_map
    if not map or not map.buttons then return end
    local pos = form:confirm_buttons_line():get_section_pos(form.confirm_focus * 2, 0)
    pcall(vim.api.nvim_win_set_cursor, winid, { start + map.buttons - 1, pos[1] })
    return
  end
  local field = form.fields[form.focus]
  if not field then return end
  local map = form.line_map[form.focus]
  if not map then return end
  local target
  if field.kind == "text" then
    target = map.input
  elseif field.custom_index and form.cursor == field.custom_index and map.input then
    target = map.input
  else
    target = map.options[form.cursor] or map.title
  end
  if not target then return end
  pcall(vim.api.nvim_win_set_cursor, winid, { start + target - 1, 4 })
end

function InlineView:focus()
  local winid = self:winid()
  if winid and vim.api.nvim_win_is_valid(winid) then
    vim.api.nvim_set_current_win(winid)
    self:move_cursor()
  end
end

function InlineView:close()
  local form = self.form
  self:unbind()
  form.sidebar.elicitation_lines = form.summary
  if form.sidebar.containers.result then form.sidebar:update_content("") end
end

return M
