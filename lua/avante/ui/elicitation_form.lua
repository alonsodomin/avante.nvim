local Popup = require("nui.popup")
local NuiText = require("nui.text")
local Highlights = require("avante.highlights")
local Utils = require("avante.utils")
local Line = require("avante.ui.line")
local Config = require("avante.config")

-- Nui popup border: 1-char border plus {0, 1} padding on each side.
local POPUP_BORDER_WIDTH = 4
local POPUP_BORDER_HEIGHT = 2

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
---@field view avante.ui.ElicitationPopupView
---@field line_map table<integer, avante.ui.ElicitationLineMap>
---@field _lines avante.ui.Line[]
---@field _closed boolean
local Form = {}
Form.__index = Form

---@class avante.ui.ElicitationPopupView
---@field form avante.ui.ElicitationForm
---@field popup NuiPopup|nil
---@field _ns_id integer|nil
---@field _augroup integer|nil
---@field _closing boolean
---@field _geom { width: integer, height: integer, row: integer }|nil
local PopupView = {}
PopupView.__index = PopupView

---Anchor the form to the input window, falling back to the result window.
---@param form avante.ui.ElicitationForm
---@return integer winid
---@return boolean anchored_to_input
local function resolve_container(form)
  for _, name in ipairs({ "input", "result" }) do
    local container = form.sidebar.containers[name]
    if container and container.winid and vim.api.nvim_win_is_valid(container.winid) then
      return container.winid, name == "input"
    end
  end
  return vim.api.nvim_get_current_win(), false
end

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
local function field_answer(field)
  if field.kind == "select" then
    local opt = field.options[field.selected]
    if not opt then return "" end
    if opt.free_form then return field.custom_text or "" end
    return opt.title or opt.value
  end
  if field.kind == "multiselect" then
    local picks = {}
    for _, opt in ipairs(field.options) do
      if field.selected[opt.value] then
        if opt.free_form then
          if field.custom_text ~= "" then table.insert(picks, field.custom_text) end
        else
          table.insert(picks, opt.title or opt.value)
        end
      end
    end
    return table.concat(picks, ", ")
  end
  if field.kind == "text" then return field.text end
  return ""
end

local M = {}

---@type table<avante.Sidebar, avante.ui.ElicitationForm>
M.forms = {}

---@type table<avante.Sidebar, avante.ui.ElicitationForm[]>
M.queue = {}

---@param request avante.acp.ElicitationRequest
---@param sidebar avante.Sidebar
---@param callback fun(action: avante.acp.ElicitationAction)
---@return avante.ui.ElicitationForm
function Form:new(request, sidebar, callback)
  local form = setmetatable({
    request = request,
    sidebar = sidebar,
    callback = callback,
    fields = build_fields(request),
    focus = 1,
    cursor = 1,
    error = nil,
    line_map = {},
    _lines = {},
    _closed = false,
  }, Form)
  form.view = PopupView:new(form)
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

function Form:is_review() return #self.fields > 0 and self.focus > #self.fields end

function Form:legend_line()
  if self:is_review() then
    return Line:new({
      { "  " },
      { "<CR>", Highlights.INLINE_HINT },
      { " submit   " },
      { "<Left>/<Right>/h/l", Highlights.INLINE_HINT },
      { " back   " },
      { "<Esc>", Highlights.INLINE_HINT },
      { " first question" },
    })
  end
  local is_last = #self.fields > 0 and self.focus >= #self.fields
  return Line:new({
    { "  " },
    { "<CR>", Highlights.INLINE_HINT },
    { is_last and " review   " or " next   " },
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
    if field.schema.description and field.schema.description ~= "" then
      push(Line:new({ { "   " .. field.schema.description, Highlights.SUGGESTION } }))
    end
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
  elseif self:is_review() then
    self.line_map[self.focus] = { title = line, options = {} }
    push(Line:new({ { "Review your answers", Highlights.REVERSED_SUBTITLE } }))
    for _, item in ipairs(self.fields) do
      push(Line:new({ { "   • " .. (item.schema.title or item.name), Highlights.REVERSED_SUBTITLE } }))
      local answer = field_answer(item)
      push(Line:new({
        {
          "     " .. (answer ~= "" and answer or "(not answered)"),
          answer ~= "" and Highlights.THIRD_TITLE or Highlights.SUGGESTION,
        },
      }))
    end
    push_blank()
  end

  push(Line:new({ { self.error or "", self.error and Highlights.AVANTE_TASK_FAILED or nil } }))
  if #self.fields > 0 then
    local counter = self:is_review() and "Review" or string.format("Question %d/%d", self.focus, #self.fields)
    push(Line:new({ { "  " .. counter, Highlights.AVANTE_COMMENT_FG } }))
  end
  push(self:legend_line())
  if not self:is_review() then push(self:legend_keys_line()) end
  return lines
end

function Form:move(delta)
  local field = self.fields[self.focus]
  if not field then return end
  if field.kind == "text" then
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
  local last = #self.fields
  if self:is_review() then
    self.focus = delta < 0 and last or 1
  elseif delta > 0 and self.focus == last then
    self.focus = last + 1
  else
    self.focus = (self.focus - 1 + delta) % last + 1
  end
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
  elseif #self.fields > 0 and self.focus == #self.fields then
    self.focus = #self.fields + 1
    self:render()
  else
    self:accept()
  end
end

function Form:back_to_first()
  self.focus = 1
  self.cursor = 1
  self.error = nil
  self:render()
  self.view:focus()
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

  local form = Form:new(request, sidebar, callback)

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
  return setmetatable(
    { form = form, popup = nil, _ns_id = nil, _augroup = nil, _closing = false, _geom = nil },
    PopupView
  )
end

function PopupView:bufnr() return self.popup and self.popup.bufnr or nil end

function PopupView:winid() return self.popup and self.popup.winid or nil end

function PopupView:show()
  local form = self.form
  self._ns_id = vim.api.nvim_create_namespace("avante_elicitation_" .. tostring(form))
  form._lines = form:build_lines()
  local container_winid, anchored_to_input = resolve_container(form)
  self._container_winid = container_winid
  self._anchored_to_input = anchored_to_input
  local geom = self:_compute_geom()
  self._geom = geom

  self.popup = Popup({
    relative = { type = "win", winid = container_winid },
    position = { row = geom.row, col = geom.col },
    size = { height = geom.height, width = geom.width },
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
  vim.api.nvim_create_autocmd("WinResized", {
    group = self._augroup,
    callback = function()
      if form._closed or self._closing then return end
      local resized = vim.v.event.windows
      if resized and #resized > 0 and not vim.tbl_contains(resized, container_winid) then return end
      self:refresh_geometry()
    end,
  })
  vim.api.nvim_create_autocmd("WinEnter", {
    group = self._augroup,
    callback = function()
      if form._closed or self._closing then return end
      local current_winid = vim.api.nvim_get_current_win()
      if current_winid == self.popup.winid then return end
      if form.sidebar:is_sidebar_winid(current_winid) then self:focus() end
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

  if anchored_to_input and form.sidebar.set_input_locked then form.sidebar:set_input_locked(true) end
end

---Compute the popup geometry from its anchor window.
---@return table|nil
function PopupView:_compute_geom()
  local form = self.form
  local winid = self._container_winid
  if not winid or not vim.api.nvim_win_is_valid(winid) then return nil end
  local width = math.max(2, vim.api.nvim_win_get_width(winid) - POPUP_BORDER_WIDTH)
  local natural_height = #form._lines
  local height = natural_height
  local row = 1
  if not self._anchored_to_input then
    row = math.max(0, vim.api.nvim_win_get_height(winid) - natural_height)
  elseif form.sidebar.get_layout and form.sidebar:get_layout() ~= "vertical" then
    height = math.max(1, math.min(natural_height, vim.api.nvim_win_get_height(winid) - POPUP_BORDER_HEIGHT))
  end
  return { width = width, height = height, row = row, col = 2 }
end

---@param geom table
function PopupView:_apply_geom(geom)
  self._geom = geom
  if not self.popup then return end
  self.popup:update_layout({
    relative = { type = "win", winid = self._container_winid },
    position = { row = geom.row, col = geom.col },
    size = { height = geom.height, width = geom.width },
  })
end

function PopupView:_sync_geometry()
  local geom = self:_compute_geom()
  if not geom then return end
  local changed = not self._geom
    or self._geom.width ~= geom.width
    or self._geom.height ~= geom.height
    or self._geom.row ~= geom.row
    or self._geom.col ~= geom.col
  if changed then self:_apply_geom(geom) end

  local form = self.form
  if
    self._anchored_to_input
    and form.sidebar.set_input_height
    and (not form.sidebar.get_layout or form.sidebar:get_layout() == "vertical")
  then
    form.sidebar:set_input_height(geom.height + POPUP_BORDER_HEIGHT)
    -- Growing the input moves it; put the popup back on top of it.
    self:_apply_geom(geom)
  end
end

function PopupView:refresh_geometry()
  if not self.popup then return end
  self:_sync_geometry()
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
  self:_sync_geometry()
end

function PopupView:bind()
  local form = self.form
  local bufnr = self.popup.bufnr
  local function map(mode, key, fn) vim.keymap.set(mode, key, fn, { buffer = bufnr, nowait = true, silent = true }) end
  for _, key in ipairs(Config.mappings.cancel.normal) do
    map("n", key, function()
      if key == "<Esc>" and form:is_review() then
        form:back_to_first()
      else
        form:cancel()
      end
    end)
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
  local map = form.line_map[form.focus]
  if not map then return end
  local field = form.fields[form.focus]
  local target
  if not field then
    target = map.title
  elseif field.kind == "text" then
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
  local form = self.form
  if self.popup then
    self._closing = true
    pcall(function() self.popup:unmount() end)
    self.popup = nil
  end
  if self._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self._augroup)
    self._augroup = nil
  end
  if self._anchored_to_input then
    if form.sidebar.set_input_height then form.sidebar:set_input_height(nil) end
    if form.sidebar.set_input_locked then form.sidebar:set_input_locked(false) end
  end
  self._anchored_to_input = false
  self._container_winid = nil
end

return M
