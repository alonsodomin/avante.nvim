local Config = require("avante.config")
local Utils = require("avante.utils")
local ElicitationForm = require("avante.ui.elicitation_form")

describe("ElicitationForm inline", function()
  local sidebars
  local original_behaviour, original_mappings

  local function new_sidebar()
    local bufnr = vim.api.nvim_create_buf(false, true)
    local winid = vim.api.nvim_open_win(bufnr, false, {
      relative = "editor",
      row = 1,
      col = 1,
      width = 60,
      height = 12,
      style = "minimal",
    })
    local sidebar = {
      containers = { result = { winid = winid, bufnr = bufnr } },
      scroll = false,
      _history_cache_invalidated = false,
      elicitation_lines = nil,
      elicitation_start = nil,
      elicitation_end = nil,
      _ns_id = vim.api.nvim_create_namespace("avante_elicitation_inline_test"),
    }

    function sidebar:update_content(_content, _opts)
      local lines = self.elicitation_lines or {}
      local text = vim.tbl_map(tostring, lines)
      local result = self.containers.result
      Utils.unlock_buf(result.bufnr)
      vim.api.nvim_buf_set_lines(result.bufnr, 0, -1, false, text)
      Utils.lock_buf(result.bufnr)
      self.elicitation_start = 1
      self.elicitation_end = #text
      vim.api.nvim_buf_clear_namespace(result.bufnr, self._ns_id, 0, -1)
      for index, line in ipairs(lines) do
        line:set_highlights(self._ns_id, result.bufnr, index - 1)
      end
    end

    table.insert(sidebars, sidebar)
    return sidebar
  end

  local function open_form(sidebar, request, callback)
    ElicitationForm:open(request, sidebar, callback or function() end)
    return ElicitationForm.forms[sidebar]
  end

  local function field(form, name)
    for _, item in ipairs(form.fields) do
      if item.name == name then return item end
    end
    return nil
  end

  local function buffer_lines(sidebar) return vim.api.nvim_buf_get_lines(sidebar.containers.result.bufnr, 0, -1, false) end

  before_each(function()
    sidebars = {}
    original_behaviour, original_mappings = Config.behaviour, Config.mappings
    Config.behaviour = { elicitation_ui_style = "inline" }
    Config.mappings = {
      cancel = { normal = { "<Esc>" } },
      confirm = { focus_window = "<C-w>f", code = "c", resp = "r", input = "i" },
    }
  end)

  after_each(function()
    ElicitationForm.cancel_all()
    ElicitationForm.forms, ElicitationForm.queue = {}, {}
    for _, sidebar in ipairs(sidebars) do
      local result = sidebar.containers.result
      if result.winid and vim.api.nvim_win_is_valid(result.winid) then
        pcall(vim.api.nvim_win_close, result.winid, true)
      end
    end
    Config.behaviour, Config.mappings = original_behaviour, original_mappings
  end)

  local schema_request = {
    sessionId = "s1",
    mode = "form",
    message = "Pick some values",
    requestedSchema = {
      type = "object",
      title = "Pick",
      required = { "single", "multi", "text", "bool" },
      properties = {
        single = {
          type = "string",
          title = "Single",
          oneOf = { { const = "a", title = "A" }, { const = "b", title = "B" } },
          default = "b",
        },
        multi = {
          type = "array",
          title = "Multi",
          items = { anyOf = { { const = "x", title = "X" }, { const = "y", title = "Y" } } },
          default = { "x" },
        },
        text = { type = "string", title = "Text", default = "hello" },
        bool = { type = "boolean", title = "Bool", default = true },
      },
    },
  }

  it("renders the form into the sidebar result buffer", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    assert.equals(1, sidebar.elicitation_start)
    assert.is_not_nil(sidebar.elicitation_end)
    assert.is_not_nil(ElicitationForm.forms[sidebar])

    local lines = buffer_lines(sidebar)
    assert.is_true(vim.tbl_contains(lines, "Bool *"))
    assert.is_true(vim.tbl_contains(lines, "   ● Yes"))
    assert.is_true(vim.tbl_contains(lines, "  Question 1/4"))
  end)

  it("navigates questions with Left/Right and h/l", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    assert.equals("bool", form.fields[form.focus].name)
    form:next_field(1)
    assert.equals("multi", form.fields[form.focus].name)
    form:next_field(-1)
    assert.equals("bool", form.fields[form.focus].name)

    vim.api.nvim_set_current_win(sidebar.containers.result.winid)
    vim.api.nvim_feedkeys("l", "x", false)
    assert.equals("multi", form.fields[form.focus].name)
    vim.api.nvim_feedkeys("h", "x", false)
    assert.equals("bool", form.fields[form.focus].name)
  end)

  it("moves options with Up/Down", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    form:move(1)
    assert.equals(2, form.cursor)
    form:move(-1)
    assert.equals(1, form.cursor)
  end)

  it("shows a summary and Yes/No/Cancel on the confirm step", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    for _ = 1, 4 do
      form:submit_step()
    end

    assert.is_true(form.confirming)
    local lines = buffer_lines(sidebar)
    assert.is_true(vim.tbl_contains(lines, "Bool *: Yes"))
    assert.is_true(vim.tbl_contains(lines, "Multi *: X"))
    assert.is_true(vim.tbl_contains(lines, "Single *: B"))
    assert.is_true(vim.tbl_contains(lines, "Text *: hello"))
    local button_line
    for _, line in ipairs(lines) do
      if line:find("%[Y%]es") then button_line = line end
    end
    assert.is_not_nil(button_line)
    assert.is_not_nil(button_line:find("%[N%]o"))
    assert.is_not_nil(button_line:find("%[C%]ancel"))
  end)

  it("returns to the first question when No is chosen", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    for _ = 1, 4 do
      form:submit_step()
    end

    form:confirm_no()

    assert.is_false(form.confirming)
    assert.equals(1, form.focus)
    assert.equals("bool", form.fields[form.focus].name)
    assert.is_not_nil(ElicitationForm.forms[sidebar])
  end)

  it("submits on Yes and replaces the form with markdown", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, schema_request, function(value) action = value end)
    for _ = 1, 4 do
      form:submit_step()
    end

    form:confirm_yes()

    assert.equals("accept", action.action)
    assert.equals("b", action.content.single)
    assert.is_true(action.content.bool)
    assert.equals("hello", action.content.text)
    assert.is_nil(ElicitationForm.forms[sidebar])
    local summary = vim.tbl_map(tostring, sidebar.elicitation_lines)
    assert.is_true(vim.tbl_contains(summary, "# Questions"))
    assert.is_true(vim.tbl_contains(summary, "## 1. Bool"))
    assert.is_true(vim.tbl_contains(summary, "## 2. Multi"))
    assert.is_true(vim.tbl_contains(summary, "Yes"))
  end)

  it("cancels the elicitation on Cancel", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, schema_request, function(value) action = value end)
    for _ = 1, 4 do
      form:submit_step()
    end

    form.confirm_focus = 3
    form:confirm_select()

    assert.equals("cancel", action.action)
    assert.is_nil(ElicitationForm.forms[sidebar])
    assert.is_nil(sidebar.elicitation_lines)
  end)

  it("edits text inline in the result buffer", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    for _ = 1, 3 do
      form:submit_step()
    end
    assert.equals("text", form.fields[form.focus].name)

    form:edit()

    assert.equals(sidebar.containers.result.winid, vim.api.nvim_get_current_win())
    assert.is_true(vim.bo[sidebar.containers.result.bufnr].modifiable)
    assert.is_false(vim.bo[sidebar.containers.result.bufnr].readonly)

    vim.cmd("noautocmd stopinsert")
    local row = sidebar.elicitation_start + form.line_map[form.focus].input
    vim.api.nvim_buf_set_lines(sidebar.containers.result.bufnr, row - 1, row, false, { "   typed" })
    form:sync_text()

    assert.equals("typed", form.fields[form.focus].text)
  end)

  it("highlights the focused option and legend keys", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    local groups = {}
    for _, mark in
      ipairs(vim.api.nvim_buf_get_extmarks(sidebar.containers.result.bufnr, sidebar._ns_id, 0, -1, { details = true }))
    do
      table.insert(groups, mark[4].hl_group)
    end

    assert.is_true(vim.tbl_contains(groups, "AvanteButtonPrimaryHover"))
    assert.is_true(vim.tbl_contains(groups, "AvanteInlineHint"))
    assert.is_true(vim.tbl_contains(groups, "AvanteCommentFg"))
  end)

  it("folds free-form companions into their question", function()
    local sidebar = new_sidebar()
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Free-form",
      requestedSchema = {
        type = "object",
        properties = {
          single = {
            type = "string",
            title = "Single",
            oneOf = { { const = "a", title = "A" }, { const = "b", title = "B" } },
          },
          single_custom = { type = "string", title = "Single (other)" },
        },
      },
    }
    local form = open_form(sidebar, request)

    assert.equals(1, #form.fields)
    assert.equals("single_custom", field(form, "single").custom_key)
    assert.equals(3, field(form, "single").custom_index)
    assert.is_not_nil(form.line_map[form.focus].input)
  end)
end)
