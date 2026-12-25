local Config = require("avante.config")
local ElicitationForm = require("avante.ui.elicitation_form")

describe("ElicitationForm", function()
  local sidebars
  local original_mappings, original_windows

  local function new_sidebar()
    local bufnr = vim.api.nvim_create_buf(false, true)
    local winid = vim.api.nvim_open_win(bufnr, false, {
      relative = "editor",
      row = 0,
      col = 1,
      width = 60,
      height = 12,
      style = "minimal",
    })
    local input_bufnr = vim.api.nvim_create_buf(false, true)
    local input_winid = vim.api.nvim_open_win(input_bufnr, false, {
      relative = "editor",
      row = 0,
      col = 1,
      width = 60,
      height = 8,
      style = "minimal",
    })
    local sidebar = {
      containers = {
        result = { winid = winid, bufnr = bufnr },
        input = { winid = input_winid, bufnr = input_bufnr },
      },
      scroll = false,
      _history_cache_invalidated = false,
      update_content = function() end,
    }
    function sidebar:is_sidebar_winid(winid_)
      for _, container in pairs(self.containers) do
        if container and container.winid == winid_ then return true end
      end
      return false
    end
    function sidebar:get_layout() return "vertical" end
    function sidebar:set_input_height(height)
      self.input_height = height
      if vim.api.nvim_win_is_valid(input_winid) then vim.api.nvim_win_set_height(input_winid, height or 8) end
    end
    function sidebar:set_input_locked(locked) self.input_locked = locked end
    table.insert(sidebars, sidebar)
    ---@cast sidebar avante.Sidebar
    return sidebar
  end

  local function open_form(sidebar, request, callback)
    ElicitationForm:open(request, sidebar, callback or function() end)
    return ElicitationForm.forms[sidebar]
  end

  ---@param form avante.ui.ElicitationForm
  ---@param name string
  ---@return avante.ui.ElicitationField
  local function field(form, name)
    for _, item in ipairs(form.fields) do
      if item.name == name then return item end
    end
    error("missing field: " .. name)
  end

  before_each(function()
    sidebars = {}
    original_mappings, original_windows = Config.mappings, Config.windows
    Config.mappings = { cancel = { normal = { "<Esc>" } } }
    Config.windows = { ask = { border = { " ", " ", " ", " ", " ", " ", " ", " " } } }
  end)

  after_each(function()
    ElicitationForm.cancel_all()
    ElicitationForm.forms, ElicitationForm.queue = {}, {}
    for _, sidebar in ipairs(sidebars) do
      for _, name in ipairs({ "result", "input" }) do
        local container = sidebar.containers[name]
        if container and container.winid and vim.api.nvim_win_is_valid(container.winid) then
          pcall(vim.api.nvim_win_close, container.winid, true)
        end
      end
    end
    Config.mappings, Config.windows = original_mappings, original_windows
  end)

  local schema_request = {
    sessionId = "s1",
    mode = "form",
    message = "Pick some values",
    requestedSchema = {
      type = "object",
      title = "Pick",
      required = { "single", "multi", "text", "bool", "num", "int" },
      properties = {
        single = {
          type = "string",
          title = "Single",
          oneOf = {
            { const = "a", title = "A" },
            { const = "b", title = "B" },
          },
          default = "b",
        },
        multi = {
          type = "array",
          title = "Multi",
          items = {
            anyOf = {
              { const = "x", title = "X" },
              { const = "y", title = "Y" },
            },
          },
          default = { "x" },
        },
        text = { type = "string", title = "Text", default = "hello" },
        bool = { type = "boolean", title = "Bool", default = true },
        num = { type = "number", title = "Num", default = 1.5 },
        int = { type = "integer", title = "Int", default = 3 },
      },
    },
  }

  local free_form_request = {
    sessionId = "s1",
    mode = "form",
    message = "Free-form",
    requestedSchema = {
      type = "object",
      title = "Free-form",
      properties = {
        single = {
          type = "string",
          title = "Single",
          oneOf = { { const = "a", title = "A" }, { const = "b", title = "B" } },
        },
        single_custom = { type = "string", title = "Single (other)", description = "Type your own answer" },
        multi = {
          type = "array",
          title = "Multi",
          items = { anyOf = { { const = "x", title = "X" }, { const = "y", title = "Y" } } },
        },
        multi_other = { type = "string", title = "Multi (other)" },
        bool = { type = "boolean", title = "Bool", default = true },
        bool_custom = { type = "string", title = "Bool (other)" },
      },
    },
  }

  it("builds fields from the requested schema with defaults", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    assert.equals(6, #form.fields)
    assert.equals("select", field(form, "single").kind)
    assert.equals(2, field(form, "single").selected)
    assert.same({ "a", "b" }, {
      field(form, "single").options[1].value,
      field(form, "single").options[2].value,
    })
    assert.equals("multiselect", field(form, "multi").kind)
    assert.is_true(field(form, "multi").selected["x"])
    assert.is_nil(field(form, "multi").selected["y"])
    assert.equals("text", field(form, "text").kind)
    assert.equals("hello", field(form, "text").text)
    assert.equals("select", field(form, "bool").kind)
    assert.equals(1, field(form, "bool").selected)
    assert.equals("text", field(form, "num").kind)
    assert.equals("1.5", field(form, "num").text)
    assert.equals("text", field(form, "int").kind)
    assert.equals("3", field(form, "int").text)
  end)

  it("accepts and maps select, multiselect, text, boolean and number fields", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, schema_request, function(value) action = value end)

    field(form, "single").selected = 1
    field(form, "multi").selected = { x = true, y = true }
    field(form, "text").text = "custom"
    field(form, "bool").selected = 2
    field(form, "num").text = "2.5"
    field(form, "int").text = "4"

    form:accept()

    assert.same({
      action = "accept",
      content = {
        single = "a",
        multi = { "x", "y" },
        text = "custom",
        bool = false,
        num = 2.5,
        int = 4,
      },
    }, action)
    assert.is_nil(ElicitationForm.forms[sidebar])
  end)

  it("accepts an empty form immediately", function()
    local sidebar = new_sidebar()
    local action
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Empty",
      requestedSchema = { type = "object", properties = {} },
    }
    local form = open_form(sidebar, request, function(value) action = value end)

    form:submit_step()

    assert.same({ action = "accept", content = {} }, action)
  end)

  it("omits unanswered optional fields", function()
    local sidebar = new_sidebar()
    local action
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Optional",
      requestedSchema = {
        type = "object",
        properties = {
          optional = { type = "string", title = "Optional" },
          required = { type = "string", title = "Required" },
        },
        required = { "required" },
      },
    }
    local form = open_form(sidebar, request, function(value) action = value end)

    field(form, "required").text = "answer"

    form:accept()

    assert.same({ action = "accept", content = { required = "answer" } }, action)
  end)

  it("blocks accept and reports an error when a required field is empty", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, schema_request, function(value) action = value end)

    field(form, "text").text = ""

    form:accept()

    assert.is_nil(action)
    assert.is_not_nil(form.error)
    assert.is_false(form._closed)

    field(form, "text").text = "filled"
    form:accept()

    assert.equals("accept", action.action)
    assert.equals("filled", action.content.text)
  end)

  it("queues a second form and shows it after the first closes", function()
    local sidebar = new_sidebar()
    local first = open_form(sidebar, schema_request, function() end)
    ElicitationForm:open(schema_request, sidebar, function() end)
    local second = ElicitationForm.queue[sidebar][1]

    assert.equals(first, ElicitationForm.forms[sidebar])
    assert.equals(1, #ElicitationForm.queue[sidebar])

    first:decline()

    assert.equals(second, ElicitationForm.forms[sidebar])
    assert.equals(0, #ElicitationForm.queue[sidebar])
  end)

  it("declines and cancels with the matching action", function()
    local sidebar = new_sidebar()
    local declined, cancelled
    local form = open_form(sidebar, schema_request, function(value) declined = value end)
    form:decline()
    assert.same({ action = "decline" }, declined)

    form = open_form(sidebar, schema_request, function(value) cancelled = value end)
    form:cancel()
    assert.same({ action = "cancel" }, cancelled)
  end)

  it("cancel(sidebar) settles the open form and flushes the queue", function()
    local sidebar = new_sidebar()
    local actions = {}
    local record = function(value) table.insert(actions, value) end
    open_form(sidebar, schema_request, record)
    open_form(sidebar, schema_request, record)

    ElicitationForm.cancel(sidebar)

    assert.same({ { action = "cancel" }, { action = "cancel" } }, actions)
    assert.is_nil(ElicitationForm.forms[sidebar])
    assert.same({}, ElicitationForm.queue[sidebar])
  end)

  it("cancel_all settles every open and queued form", function()
    local first_sidebar = new_sidebar()
    local second_sidebar = new_sidebar()
    local actions = {}
    local record = function(value) table.insert(actions, value) end

    open_form(first_sidebar, schema_request, record)
    open_form(first_sidebar, schema_request, record)
    open_form(second_sidebar, schema_request, record)

    ElicitationForm.cancel_all()

    assert.equals(3, #actions)
    for _, action in ipairs(actions) do
      assert.same({ action = "cancel" }, action)
    end
    assert.is_nil(ElicitationForm.forms[first_sidebar])
    assert.is_nil(ElicitationForm.forms[second_sidebar])
  end)

  it("settles the form when the popup window is closed directly", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, schema_request, function(value) action = value end)

    vim.api.nvim_win_close(form.view.popup.winid, true)

    assert.is_true(vim.wait(500, function() return action ~= nil end, 10))
    assert.same({ action = "cancel" }, action)
    assert.is_nil(ElicitationForm.forms[sidebar])
  end)

  it("anchors to the input width and follows resizes", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    assert.equals(sidebar.containers.input.winid, form.view._container_winid)
    assert.equals(56, vim.api.nvim_win_get_width(form.view.popup.winid))

    -- Headless Nvim does not deliver the deferred WinResized event.
    vim.api.nvim_win_set_width(sidebar.containers.input.winid, 40)
    vim.api.nvim_exec_autocmds("WinResized", {})

    assert.equals(36, vim.api.nvim_win_get_width(form.view.popup.winid))
  end)

  it("resizes the input to the form height and restores it on close", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    assert.is_true(sidebar.input_locked)
    assert.equals(
      vim.api.nvim_win_get_height(form.view.popup.winid) + 2,
      vim.api.nvim_win_get_height(sidebar.containers.input.winid)
    )

    for _ = 1, 6 do form:submit_step() end
    assert.equals(
      vim.api.nvim_win_get_height(form.view.popup.winid) + 2,
      vim.api.nvim_win_get_height(sidebar.containers.input.winid)
    )

    form:decline()
    assert.equals(8, vim.api.nvim_win_get_height(sidebar.containers.input.winid))
    assert.is_false(sidebar.input_locked)
  end)

  it("clamps to the input height in the horizontal layout without resizing it", function()
    local sidebar = new_sidebar()
    sidebar.get_layout = function() return "horizontal" end
    local form = open_form(sidebar, schema_request)
    for _ = 1, 6 do form:submit_step() end

    assert.equals(6, vim.api.nvim_win_get_height(form.view.popup.winid))
    assert.equals(8, vim.api.nvim_win_get_height(sidebar.containers.input.winid))
    assert.is_nil(sidebar.input_height)
    assert.is_true(sidebar.input_locked)
  end)

  it("returns focus to the form when re-entering the sidebar", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    assert.equals(form.view.popup.winid, vim.api.nvim_get_current_win())

    vim.api.nvim_set_current_win(sidebar.containers.result.winid)

    assert.is_true(vim.wait(500, function()
      return vim.api.nvim_get_current_win() == form.view.popup.winid
    end, 10))
  end)

  it("shows one question at a time and navigates with Tab", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)

    assert.equals("bool", form.fields[form.focus].name)
    form:submit_step()
    assert.equals("int", form.fields[form.focus].name)
    assert.equals(1, form.cursor)
    form:next_field(1)
    assert.equals("multi", form.fields[form.focus].name)
    form:next_field(-1)
    assert.equals("int", form.fields[form.focus].name)
    form:next_field(-1)
    assert.equals("bool", form.fields[form.focus].name)
    form:next_field(-1)
    assert.equals("text", form.fields[form.focus].name)
  end)

  it("keeps an invalid required question in place", function()
    local sidebar = new_sidebar()
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Required",
      requestedSchema = {
        type = "object",
        properties = { answer = { type = "string", title = "Answer" } },
        required = { "answer" },
      },
    }
    local form = open_form(sidebar, request)

    form:submit_step()

    assert.equals(1, form.focus)
    assert.is_not_nil(form.error)
    assert.is_false(form._closed)
  end)

  it("shows a review step listing every question and answer", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    for _ = 1, 6 do
      form:submit_step()
    end

    assert.equals(7, form.focus)
    local lines = vim.api.nvim_buf_get_lines(form.view.popup.bufnr, 0, -1, false)
    assert.is_true(vim.tbl_contains(lines, "Review your answers"))
    assert.is_true(vim.tbl_contains(lines, "   • Bool"))
    assert.is_true(vim.tbl_contains(lines, "     Yes"))
    assert.is_true(vim.tbl_contains(lines, "   • Multi"))
    assert.is_true(vim.tbl_contains(lines, "     X"))
    assert.is_true(vim.tbl_contains(lines, "   • Single"))
    assert.is_true(vim.tbl_contains(lines, "     B"))
    assert.is_true(vim.tbl_contains(lines, "   • Text"))
    assert.is_true(vim.tbl_contains(lines, "     hello"))
    assert.is_true(vim.tbl_contains(lines, "  Review"))
  end)

  it("submits from the review step with CR", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, schema_request, function(value) action = value end)
    for _ = 1, 6 do
      form:submit_step()
    end

    form:submit_step()

    assert.equals("accept", action.action)
    assert.equals("hello", action.content.text)
    assert.is_nil(ElicitationForm.forms[sidebar])
  end)

  it("moves between the review step and the questions", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    for _ = 1, 6 do
      form:submit_step()
    end
    assert.equals(7, form.focus)

    form:next_field(-1)
    assert.equals(6, form.focus)
    assert.equals("text", form.fields[form.focus].name)

    form:next_field(1)
    assert.equals(7, form.focus)

    form:next_field(1)
    assert.equals(1, form.focus)
    assert.equals("bool", form.fields[form.focus].name)
  end)

  it("returns to the first question from the review step with Esc", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    for _ = 1, 6 do
      form:submit_step()
    end
    assert.equals(7, form.focus)

    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, true, true), "x", false)

    assert.equals(1, form.focus)
    assert.equals("bool", form.fields[form.focus].name)
    assert.is_nil(form.error)
    assert.is_not_nil(ElicitationForm.forms[sidebar])
  end)

  it("cancels from a question step with Esc", function()
    local sidebar = new_sidebar()
    local action
    open_form(sidebar, schema_request, function(value) action = value end)

    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, true, true), "x", false)

    assert.is_true(vim.wait(500, function() return action ~= nil end, 10))
    assert.same({ action = "cancel" }, action)
    assert.is_nil(ElicitationForm.forms[sidebar])
  end)

  it("edits text inline without opening a floating input", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    for _ = 1, 5 do
      form:submit_step()
    end
    assert.equals("text", form.fields[form.focus].kind)

    form:edit()

    assert.equals(form.view.popup.winid, vim.api.nvim_get_current_win())
    assert.is_true(vim.bo[form.view.popup.bufnr].modifiable)
    assert.is_false(vim.bo[form.view.popup.bufnr].readonly)
    vim.cmd("noautocmd stopinsert")
    vim.api.nvim_buf_set_lines(
      form.view.popup.bufnr,
      form.line_map[form.focus].input - 1,
      form.line_map[form.focus].input,
      false,
      { "   typed" }
    )
    form:sync_text()

    assert.equals("typed", form.fields[form.focus].text)
  end)

  it("highlights the focused option and the legend keys", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, schema_request)
    local lines = vim.api.nvim_buf_get_lines(form.view.popup.bufnr, 0, -1, false)
    assert.is_true(vim.tbl_contains(lines, "Bool *"))
    assert.is_true(vim.tbl_contains(lines, "   ● Yes"))

    local groups = {}
    for _, mark in
      ipairs(vim.api.nvim_buf_get_extmarks(form.view.popup.bufnr, form.view._ns_id, 0, -1, { details = true }))
    do
      table.insert(groups, mark[4].hl_group)
    end

    assert.is_true(vim.tbl_contains(groups, "AvanteButtonPrimaryHover"))
    assert.is_true(vim.tbl_contains(groups, "AvanteInlineHint"))
    assert.is_true(vim.tbl_contains(groups, "AvanteCommentFg"))
  end)

  it("shows the question description right before the choices", function()
    local sidebar = new_sidebar()
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Pick",
      requestedSchema = {
        type = "object",
        properties = {
          single = {
            type = "string",
            title = "Single",
            description = "Choose one option",
            oneOf = { { const = "a", title = "A" }, { const = "b", title = "B" } },
          },
        },
        required = { "single" },
      },
    }
    local form = open_form(sidebar, request)
    local lines = vim.api.nvim_buf_get_lines(form.view.popup.bufnr, 0, -1, false)

    local description_line, option_line
    for index, text in ipairs(lines) do
      if text == "   Choose one option" then description_line = index end
      if text == "   ● A" then option_line = index end
    end

    assert.is_not_nil(description_line)
    assert.is_not_nil(option_line)
    assert.is_true(description_line < option_line)
  end)

  it("folds free-form companions into their question", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, free_form_request)

    assert.equals(3, #form.fields)
    assert.same({ "bool", "multi", "single" }, vim.tbl_map(function(item) return item.name end, form.fields))
    assert.equals("single_custom", field(form, "single").custom_key)
    assert.equals(3, field(form, "single").custom_index)
    assert.same({ "a", "b", "other" }, vim.tbl_map(function(opt) return opt.value end, field(form, "single").options))
    assert.equals("multi_other", field(form, "multi").custom_key)
    assert.equals("bool_custom", field(form, "bool").custom_key)
  end)

  it("reuses an explicit other sentinel as the free-form option", function()
    local sidebar = new_sidebar()
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Sentinel",
      requestedSchema = {
        type = "object",
        properties = {
          q = {
            type = "string",
            title = "Q",
            oneOf = { { const = "a", title = "A" }, { const = "other", title = "Other answer" } },
          },
          q_other = { type = "string", title = "Q (other)" },
        },
      },
    }
    local form = open_form(sidebar, request)

    assert.equals(1, #form.fields)
    assert.equals(2, #field(form, "q").options)
    assert.equals(2, field(form, "q").custom_index)
    assert.is_true(field(form, "q").options[2].free_form)
    assert.equals("Other answer", field(form, "q").options[2].title)
  end)

  it("sends the free-form text as the single-select answer", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, free_form_request, function(value) action = value end)
    local single = field(form, "single")
    single.selected = single.custom_index
    single.custom_text = "typed"

    form:accept()

    assert.equals("typed", action.content.single_custom)
    assert.is_nil(action.content.single)
  end)

  it("keeps real multiselect picks and sends the free-form text separately", function()
    local sidebar = new_sidebar()
    local action
    local form = open_form(sidebar, free_form_request, function(value) action = value end)
    local multi = field(form, "multi")
    multi.selected = { x = true, other = true }
    multi.custom_text = "typed"

    form:accept()

    assert.same({ "x" }, action.content.multi)
    assert.equals("typed", action.content.multi_other)
  end)

  it("counts typed free-form text as answering a required question", function()
    local sidebar = new_sidebar()
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Required",
      requestedSchema = {
        type = "object",
        properties = {
          bool = { type = "boolean", title = "Bool", default = true },
          bool_custom = { type = "string", title = "Bool (other)" },
          other = { type = "string", title = "Other" },
        },
        required = { "bool" },
      },
    }
    local form = open_form(sidebar, request)
    local bool = field(form, "bool")
    form.cursor = bool.custom_index
    bool.selected = bool.custom_index
    bool.custom_text = "typed"

    form:submit_step()

    assert.equals(2, form.focus)
    assert.is_nil(form.error)
    assert.is_not_nil(ElicitationForm.forms[sidebar])
  end)

  it("blocks a required question answered only by an empty free-form option", function()
    local sidebar = new_sidebar()
    local request = {
      sessionId = "s1",
      mode = "form",
      message = "Required",
      requestedSchema = {
        type = "object",
        properties = {
          bool = { type = "boolean", title = "Bool", default = true },
          bool_custom = { type = "string", title = "Bool (other)" },
        },
        required = { "bool" },
      },
    }
    local form = open_form(sidebar, request)
    local bool = field(form, "bool")
    form.cursor = bool.custom_index
    bool.selected = bool.custom_index

    form:submit_step()

    assert.equals(1, form.focus)
    assert.is_not_nil(form.error)
  end)

  it("edits the always-visible free-form input inline", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, free_form_request)
    local single = field(form, "single")
    form.focus = 3
    form.cursor = single.custom_index
    form:render()

    assert.is_not_nil(form.line_map[form.focus].input)
    form:edit()
    assert.equals(form.view.popup.winid, vim.api.nvim_get_current_win())
    assert.equals(single.custom_index, single.selected)
    vim.cmd("noautocmd stopinsert")
    vim.api.nvim_buf_set_lines(
      form.view.popup.bufnr,
      form.line_map[form.focus].input - 1,
      form.line_map[form.focus].input,
      false,
      { "   typed" }
    )
    form:sync_text()

    assert.equals("typed", single.custom_text)
  end)

  it("renders a tick for selected multiselect options", function()
    local sidebar = new_sidebar()
    local form = open_form(sidebar, free_form_request)
    local multi = field(form, "multi")
    form.focus = 2
    multi.selected = { x = true }
    form:render()
    local lines = vim.api.nvim_buf_get_lines(form.view.popup.bufnr, 0, -1, false)

    assert.is_true(vim.tbl_contains(lines, "   [✓] X"))
    assert.is_true(vim.tbl_contains(lines, "   [ ] Y"))
  end)
end)
