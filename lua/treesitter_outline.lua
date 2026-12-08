local M = {}

-- Neovim 0.11 deprecates vim.tbl_islist. Older telescope still calls it from
-- finders.new_table and layout resolve when this picker opens.
if vim.islist then
  vim.tbl_islist = vim.islist
end

local has_telescope, telescope = pcall(require, "telescope")
if not has_telescope then
  vim.notify("telescope.nvim not found", vim.log.levels.ERROR)
  return M
end

local pickers = require("telescope.pickers")
local finders = require("telescope.finders")
local conf = require("telescope.config").values
local actions = require("telescope.actions")
local action_state = require("telescope.actions.state")

---------------------------------------------------------------------
-- Icons (Nerd Font recommended)
---------------------------------------------------------------------
local ICONS = {
  function_ = "󰊕",
  method    = "󰆧",
  struct    = "󰙅",
  class     = "󰌗",
  enum      = "󰕘",
  macro     = "󰏿",
  heading   = "󰉫",
  variable  = "󰀫",
  module    = "󰏗",
  label     = "󰌋",
  default   = "󰈙",
}

---------------------------------------------------------------------
-- Filetype → Treesitter language map
---------------------------------------------------------------------
local LANG_MAP = {
  c = "c",
  cpp = "cpp",
  java = "java",
  python = "python",
  lua = "lua",
  bash = "bash",
  sh = "bash",
  xml = "xml",
  asm = "asm",
  s = "asm",
  S = "asm",
  cs = "c_sharp",
  make = "make",
  diff = "diff",
  patch = "diff",
  git = "diff",
  gitsendemail = "diff",
  vue = "vue",
  php = "php",
  markdown = "markdown",
  rst = "rst",
  qmljs = "qmljs",
  rust = "rust",
  kconfig = "kconfig",
  dts = "devicetree",
  udevrules = "udev",
  bp = "bp",
  bitbake = "bitbake",
  toml = "toml",
  json = "json",
  -- JSON Lines parses line by line; the json grammar recovers from the
  -- error node between documents and still yields every pair.
  jsonl = "json",
}

-- Neither Neovim nor nvim-treesitter registers a Treesitter language for the
-- 'git' filetype that Fugitive uses for its commit/log/diff views, so a plain
-- `vim.treesitter.start(buf)` fails there ("Parser could not be created ...
-- language git") and the buffer keeps only Vim regex syntax. The diff grammar
-- parses these views fine (non-diff lines become context nodes), so register
-- the language this plugin already resolves those filetypes to. Only fill the
-- gap: leave an existing user registration alone.
for _, ft in ipairs({ "git", "gitsendemail" }) do
  if vim.treesitter.language.get_lang(ft) == ft then
    vim.treesitter.language.register("diff", ft)
  end
end

---------------------------------------------------------------------
-- Treesitter queries (semantic captures)
---------------------------------------------------------------------
local QUERIES = {
  c = [[
    (function_definition
      declarator: [
        (function_declarator declarator: (identifier) @function_)
        (pointer_declarator declarator:
          (function_declarator declarator: (identifier) @function_))
      ])
    (struct_specifier name: (type_identifier) @struct body:(_))
    (enum_specifier name: (type_identifier) @enum body:(_))
    (preproc_function_def name: (identifier) @macro)
  ]],

  cpp = [[
    (function_definition declarator: (function_declarator declarator: (_) @function_))
    (class_specifier name: (type_identifier) @class)
    (struct_specifier name: (type_identifier) @struct body:(_))
    (enum_specifier name: (type_identifier) @enum body:(_))
    (preproc_function_def name: (identifier) @macro)
  ]],

  asm= [[
    (label (ident) @label)
  ]],

  rust = [[
    (source_file (function_item name: (identifier) @function_))
    (struct_item name: (_) @struct body: (_))
    (enum_item name: (_) @enum)
    (trait_item (visibility_modifier) name: (_) @impl_trait body: (_))
    (impl_item trait: (_) @impl_trait @impl_trait type: (_) @impl_for body: (declaration_list (function_item name: (identifier) @method)))
    (impl_item trait: (_)? type: (_) @impl_for body: (declaration_list (function_item name: (identifier) @method)))
  ]],

  lua = [[
    (function_declaration name: (_) @function_)
    (assignment_statement
      (variable_list (identifier) @function_)
      (expression_list (function_definition)))
  ]],

  python = [[
    (function_definition name: (identifier) @function_)
    (class_definition name: (identifier) @class)
  ]],

  java = [[
    (method_declaration name: (identifier) @method)
    (class_declaration name: (identifier) @class)
    (constructor_declaration name: (identifier) @method)
  ]],

  bash = [[
    (function_definition name: (word) @function_)
  ]],

  c_sharp = [[
    (method_declaration name: (identifier) @method)
    (constructor_declaration name: (identifier) @method)
    (class_declaration name: (identifier) @class)
    (struct_declaration name: (identifier) @struct)
    (enum_declaration name: (identifier) @enum)
  ]],

  markdown = [[
    (section (atx_heading) @heading)
  ]],

  rst = [[
    (section (title) @heading)
  ]],

  qmljs = [[
    (ui_object_definition type_name: (identifier) @class)
  ]],

  -- Git-style diffs put both sides in the `diff --git` command. Plain
  -- unified diffs instead have adjacent `---`/`+++` pairs, so both sides are
  -- captured and the new one is preferred (except for deletions, where
  -- `+++` is /dev/null and the old side holds the real path).
  diff= [[
    (block (command (filename) @label))
    (source (old_file (filename) @diff_old) . (new_file (filename) @diff_new))
  ]],

  kconfig= [[
    (config name: (_) @label)
    (menu name: (_) @struct)
    (source (string (string_content) @label))
  ]],

  devicetree= [[
    (node name: (reference) @label)
    (node name: (identifier) @label)
    (node label: (identifier) @label name: (identifier))
    (node name: (identifier) @impl_trait address: (unit_address) @method)
  ]],

  udev= [[
    (rule (match) @label)
  ]],

  -- A Blueprint module's `name` is a property inside its body, so the picker
  -- shows the module type followed by the name (cc_library_shared: foo).
  -- The name is resolved in Lua rather than in the query because a few
  -- modules (soong_namespace) have no name and should still be listed.
  bp= [[
    (module type: (_) @bp_type)
    (assignment left: (identifier) @bp_var)
  ]],

  -- `define ... endef` blocks are scanned from the buffer lines instead (see
  -- scan_make_defines): the make grammar cannot parse names containing
  -- $(...) and then misparses the entire block body as rules.
  -- Targets are not always plain words: `$(TARGET): $(OUTDIR)` parses its
  -- target as a variable_reference, and `$(OUTDIR)/%.o` as a concatenation.
  -- Capture every target node shape so those rules get an outline entry too.
  -- Top-level variable assignments are matched from the makefile root, so
  -- reassignments inside conditionals (wifi_hal_cflags += ... in an ifdef)
  -- do not each produce an entry.
  make= [[
    (rule (targets [
      (word)
      (variable_reference)
      (concatenation)
      (function_call)
    ] @label))
    (makefile (variable_assignment name: (word) @mk_var))
  ]],

  bitbake= [[
    (function_definition (identifier) @function)
    (inherit_directive (inherit_path)) @label
    (python_function_definition name: (_) @function)
    (anonymous_python_function (identifier) @function)

  ]],

  toml= [[
    (table (dotted_key) @label)
    (table (bare_key) @label)
    (table_array_element (bare_key) @label)
    (table_array_element (dotted_key) @label)
  ]],

  json= [[
    (pair key: (string) @json_key value: (_) @json_value)
  ]],
}

---------------------------------------------------------------------
-- JSON helpers
---------------------------------------------------------------------
-- Values longer than this are truncated in the picker; the preview still
-- shows the full text.
local JSON_VALUE_MAX = 100

-- Blueprint names normally use interpreted strings, but raw strings
-- (backticks) are also valid; strip whichever quote the value carries.
local function strip_quotes(s)
  local quote = s:sub(1, 1)
  if #s >= 2 and (quote == '"' or quote == "`") and s:sub(-1) == quote then
    return s:sub(2, -2)
  end
  return s
end

-- vim.treesitter.get_node_text is a C call per node and dominates runtime on
-- multi-MB dumps (18k entries: 5.4 s with it, 0.5 s with this). Read the
-- buffer once, then slice nodes out by byte range instead.
local function make_text_getter(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return function(node)
    local start_row, start_col, end_row, end_col = node:range()
    local line = lines[start_row + 1]
    if line and start_row == end_row then
      return line:sub(start_col + 1, end_col)
    end
    -- Multi-line nodes (never a key or a scalar value) fall back to the API.
    return vim.treesitter.get_node_text(node, bufnr)
  end
end

-- Packet exports (Wireshark → Elasticsearch) expand a bitmask into a
-- "<field>_tree" subtree holding one "0"/"1" leaf per bit. Those leaves
-- drown out the real fields, so anything below such a key is skipped.
local function under_bit_tree(node, get_text)
  local cur = node:parent()
  while cur do
    if cur:type() == "pair" then
      local key = cur:field("key")[1]
      if key and strip_quotes(get_text(key)):match("_tree$") then
        return true
      end
    end
    cur = cur:parent()
  end
  return false
end

---------------------------------------------------------------------
-- Makefile define blocks
---------------------------------------------------------------------
-- tree-sitter-make recognizes `define name ... endef` only when the name is a
-- plain word. A name with a variable in it (define Package/$(PKG_NAME), common
-- in OpenWrt/LuCI makefiles) makes the parser give up on the block and read
-- its body as rules, so recover every block from the buffer lines.
-- GNU make allows nested defines: `stack` tracks them for indentation, and
-- `body` marks lines inside a block so bogus rule matches there can be dropped.
local function scan_make_defines(bufnr)
  local items = {}
  local body = {}
  local stack = {}
  local filename = vim.api.nvim_buf_get_name(bufnr)

  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    if #stack > 0 then
      body[lnum] = true
    end

    local name = line:match("^%s*define%s+(.-)%s*$")
    if name then
      table.insert(items, {
        text = string.format("%s%s  %s", string.rep("  ", #stack), ICONS.function_, name),
        kind = "function_",
        filename = filename,
        lnum = lnum,
      })
      stack[#stack + 1] = lnum
    elseif line:match("^%s*endef%s*$") then
      table.remove(stack)
    end
  end

  return items, body
end

---------------------------------------------------------------------
-- Android.mk modules
---------------------------------------------------------------------
-- A module is a `LOCAL_MODULE := <name>` (or `LOCAL_PACKAGE_NAME := <name>`
-- for apps) assignment terminated by the `include $(BUILD_*)` that selects
-- its build kind. Pair the two so the outline shows the build include
-- followed by the module name, e.g.
-- `include $(BUILD_STATIC_LIBRARY): libwifi-hal-common`.
-- Prebuilt modules name their list entries instead; each entry becomes its
-- own row. Several assignments of one list inside conditional branches are
-- all collected until the terminating BUILD include.
local PREBUILT_MODULE_VARS = {
  LOCAL_PREBUILT_LIBS = true,
  LOCAL_PREBUILT_EXECUTABLES = true,
  LOCAL_PREBUILT_JAVA_LIBRARIES = true,
}

local function scan_make_android_modules(bufnr)
  local items = {}
  local filename = vim.api.nvim_buf_get_name(bufnr)
  local module_name, module_lnum
  local prebuilt = {}

  local function add(lnum, build, name)
    table.insert(items, {
      text = string.format("%s  include $(%s): %s", ICONS.module, build, name),
      kind = "module",
      filename = filename,
      lnum = lnum,
    })
  end

  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    -- CLEAR_VARS starts a fresh module block; drop any pending assignments.
    if line:match("^%s*include%s+%$%(CLEAR_VARS%)") then
      module_name, module_lnum = nil, nil
      prebuilt = {}
    else
      local name = line:match("^%s*LOCAL_MODULE%s*[:+?]?=%s*(.-)%s*$")
        or line:match("^%s*LOCAL_PACKAGE_NAME%s*[:+?]?=%s*(.-)%s*$")
      if name and name ~= "" then
        module_name = name
        module_lnum = lnum
      end

      local var, value = line:match("^%s*(LOCAL_PREBUILT_[%w_]+)%s*[:+?]?=%s*(.-)%s*$")
      if var and PREBUILT_MODULE_VARS[var] then
        local names = {}
        for word in value:gmatch("%S+") do
          names[#names + 1] = word
        end
        if #names > 0 then
          prebuilt[#prebuilt + 1] = { lnum = lnum, names = names }
        end
      end
    end

    local build = line:match("^%s*%-?include%s+%$%((BUILD_[%w_]+)%)")
    if build then
      if module_name then
        add(module_lnum, build, module_name)
      end
      for _, entry in ipairs(prebuilt) do
        for _, name in ipairs(entry.names) do
          add(entry.lnum, build, name)
        end
      end
      module_name, module_lnum = nil, nil
      prebuilt = {}
    end
  end

  return items
end

---------------------------------------------------------------------
-- HIDL (.hal) interface definitions
---------------------------------------------------------------------
-- No Treesitter grammar is installed for HIDL, and its `interface` and
-- `generates (...)` syntax defeats both the C and Java grammars, so read the
-- declarations straight from the buffer. Interfaces become class entries and
-- their methods function entries; struct/safe_union/enum/typedef declarations
-- get their own rows.
local function strip_hal_comments(lines)
  local code = {}
  local in_block = false

  for i, line in ipairs(lines) do
    local out = {}
    local pos = 1
    while pos <= #line do
      if in_block then
        local close = line:find("*/", pos, true)
        if not close then
          pos = #line + 1
        else
          in_block = false
          pos = close + 2
        end
      else
        local block = line:find("/*", pos, true)
        local comment = line:find("//", pos, true)
        if comment and (not block or comment < block) then
          out[#out + 1] = line:sub(pos, comment - 1)
          pos = #line + 1
        elseif block then
          out[#out + 1] = line:sub(pos, block - 1)
          in_block = true
          pos = block + 2
        else
          out[#out + 1] = line:sub(pos)
          pos = #line + 1
        end
      end
    end
    code[i] = table.concat(out)
  end

  return code
end

-- Annotations (`@entry`, `@callflow(next="foo")`) sit on their own lines
-- before the method they decorate. Drop them so the `(` inside a callflow
-- argument is not mistaken for the method's parameter list.
local function strip_hal_annotations(s)
  while true do
    local after = select(2, s:find("^%s*@[%w_%.]+%s*%b()"))
      or select(2, s:find("^%s*@[%w_%.]+"))
    if not after then
      return s
    end
    s = s:sub(after + 1)
  end
end

-- A declaration line can appear at the top level or nested inside an
-- interface, so recognize it regardless of the current brace depth. The last
-- return value marks interfaces, whose body depth the caller must track.
local function hal_declaration(s)
  -- `interface server;` is a field typed as the inner `interface` keyword,
  -- not an interface declaration; require the declaration shapes instead
  -- (brace on this line, `extends`, or nothing after the name).
  local name = s:match("^interface%s+([%w_]+)%s*$")
    or s:match("^interface%s+([%w_]+)%s*{")
    or s:match("^interface%s+([%w_]+)%s+extends")
  if name then
    return "class", ICONS.class, name, true
  end

  local kw, decl = s:match("^(struct)%s+([%w_]+)")
  if not kw then
    kw, decl = s:match("^(union)%s+([%w_]+)")
  end
  if not kw then
    kw, decl = s:match("^(safe_union)%s+([%w_]+)")
  end
  if kw then
    return "struct", ICONS.struct, decl, false
  end

  name = s:match("^enum%s+([%w_]+)")
  if name then
    return "enum", ICONS.enum, name, false
  end

  local typedef = s:match("^typedef%s+(.-);")
  local alias = typedef and typedef:match("([%w_]+)%s*$")
  if alias then
    return "label", ICONS.label, alias, false
  end
end

local function scan_hal(bufnr)
  local lines = strip_hal_comments(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
  local filename = vim.api.nvim_buf_get_name(bufnr)
  local items = {}

  local depth = 0
  local interfaces = {} -- body depths of the interfaces we are inside
  local stmt, stmt_lnum

  local function add(kind, icon, name, lnum)
    items[#items + 1] = {
      text = string.format("%s  %s", icon, name),
      kind = kind,
      filename = filename,
      lnum = lnum,
    }
  end

  local function flush_method()
    if not stmt then
      return
    end

    local lnum = stmt_lnum
    local text = strip_hal_annotations(table.concat(stmt, " "))
    stmt, stmt_lnum = nil, nil

    local paren = text:find("(", 1, true)
    if not paren then
      return
    end
    -- `oneway onVsync(...)`, `getEventReceiver(...) generates (...)` and
    -- `void bar(...)` all place the method name right before its arguments.
    local name = text:sub(1, paren - 1):match("([%w_]+)%s*$")
    if name then
      add("method", ICONS.method, name, lnum)
    end
  end

  for lnum, line in ipairs(lines) do
    local s = vim.trim(line)
    local body_depth = interfaces[#interfaces]
    local in_body = body_depth ~= nil and depth == body_depth

    if in_body and s:match("^}") then
      -- Closing `};` of the interface: drop any incomplete statement.
      stmt, stmt_lnum = nil, nil
      table.remove(interfaces)
    elseif s ~= "" then
      local kind, icon, name, is_interface = hal_declaration(s)
      if kind then
        -- Types may be declared inside an interface; they end any pending
        -- method statement and do not count as methods.
        stmt, stmt_lnum = nil, nil
        add(kind, icon, name, lnum)
        if is_interface then
          interfaces[#interfaces + 1] = depth + 1
        end
      elseif in_body then
        stmt = stmt or {}
        stmt_lnum = stmt_lnum or lnum
        stmt[#stmt + 1] = s
        if s:find(";", 1, true) then
          flush_method()
        end
      end
    end

    depth = depth + select(2, s:gsub("{", "")) - select(2, s:gsub("}", ""))
  end

  return items
end

---------------------------------------------------------------------
-- Blueprint module names
---------------------------------------------------------------------
-- Resolve the `name` property of a module body. Some module kinds (notably
-- soong_namespace) have no name property at all.
local function bp_module_name(module, bufnr)
  for child in module:iter_children() do
    if child:type() == "property" then
      local field = child:field("field")[1]
      if field and vim.treesitter.get_node_text(field, bufnr) == "name" then
        local value = child:field("value")[1]
        if value then
          return strip_quotes(vim.treesitter.get_node_text(value, bufnr))
        end
      end
    end
  end
end

---------------------------------------------------------------------
-- Diff paths
---------------------------------------------------------------------
-- A `diff --git` command carries both sides in one filename node, e.g.
-- "a/path b/path" (or "a/old b/new" for renames, quoted when the path has
-- spaces). Show the new-side repo-relative path only.
local function diff_file_path(s)
  local path = s:match('^"a/.-" "b/(.-)"$') or s:match("^a/.- b/(.+)$")
  if path then
    return path
  end
  -- Single-side nodes (new_file/old_file) and --no-prefix diffs. Deletions
  -- fall back to the old side, which keeps its a/ prefix.
  return s:match('^"b/(.-)"$') or s:match("^b/(.+)$")
    or s:match('^"a/(.-)"$') or s:match("^a/(.+)$") or s
end

---------------------------------------------------------------------
-- Main function
---------------------------------------------------------------------
-- Treesitter-backed outline for one language. Returns nil after notifying
-- when the language has no query or no parser.
local function collect_treesitter_items(bufnr, lang)
  local query_str = QUERIES[lang]
  if not query_str then
    vim.notify("No Treesitter query for: " .. lang, vim.log.levels.WARN)
    return nil
  end

  -- For buffers without a real file (e.g. fugitive gdiff, quickfix), Treesitter
  -- may not have a parser registered. Try to get one; if it fails, create a
  -- temporary parser from the buffer's content.
  local parser = vim.treesitter.get_parser(bufnr, lang)
  if not parser then
    -- Try to install/get the parser dynamically
    local ok, result = pcall(vim.treesitter.start, bufnr, lang)
    if not ok then
      vim.notify("No Treesitter parser for: " .. lang .. " (install nvim-treesitter)", vim.log.levels.WARN)
      return nil
    end
    parser = vim.treesitter.get_parser(bufnr, lang)
    if not parser then
      vim.notify("No Treesitter parser for: " .. lang, vim.log.levels.WARN)
      return nil
    end
  end

  local tree = parser:parse()[1]
  local root = tree:root()
  local query = vim.treesitter.query.parse(lang, query_str)

  local items = {}

  -- Only JSON pulls text per node (json and jsonl both land here); every
  -- other language keeps using get_node_text.
  local json_text = (lang == "json") and make_text_getter(bufnr) or nil

  local make_items, make_body
  if lang == "make" then
    make_items, make_body = scan_make_defines(bufnr)
    vim.list_extend(make_items, scan_make_android_modules(bufnr))
  end

  for _, match in query:iter_matches(root, bufnr) do
    local trait, target, method
    local json_key, json_value
    local bp_type, bp_var
    local mk_var
    local diff_old, diff_new
    local fallback_node, fallback_capture

    --  Collect
    for id, nodes in pairs(match) do
      local capture = query.captures[id]
      local node = nodes[1]

      if capture == "impl_trait" then
        trait = vim.treesitter.get_node_text(node, bufnr)
      elseif capture == "impl_for" then
        target = vim.treesitter.get_node_text(node, bufnr)
      elseif capture == "method" then
        method = node
      elseif capture == "json_key" then
        json_key = node
      elseif capture == "json_value" then
        json_value = node
      elseif capture == "bp_type" then
        bp_type = node
      elseif capture == "bp_var" then
        bp_var = node
      elseif capture == "mk_var" then
        mk_var = node
      elseif capture == "diff_old" then
        diff_old = node
      elseif capture == "diff_new" then
        diff_new = node
      else
        -- store normal symbols for fallback
        fallback_node = node
        fallback_capture = capture
      end
    end
    -- Decide & insert ONCE
  
    -- impl method
    if method then
      local row = select(1, method:range())
      local name = vim.treesitter.get_node_text(method, bufnr)
      if trait then
        table.insert(items, {
          text = string.format("󰆧 %s::%s → %s", trait, name, target),
          kind = "method",
          filename = vim.api.nvim_buf_get_name(bufnr),
          lnum = row + 1,
        })
      elseif target then
        table.insert(items, {
          text = string.format("󰆧 %s → %s",name, target),
          kind = "method",
          filename = vim.api.nvim_buf_get_name(bufnr),
          lnum = row + 1,
        })
       else
         table.insert(items, {
           text = string.format("󰆧 %s",name),
           kind = "method",
           filename = vim.api.nvim_buf_get_name(bufnr),
           lnum = row + 1,
         })
      end
    -- JSON field: one entry per scalar, carrying its value so the picker can
    -- be searched by content (e.g. "wlan_radio", "0x002c"). Objects and
    -- arrays are containers, not fields, so they are left out.
    elseif json_key and json_value and json_text then
      local vtype = json_value:type()
      if vtype ~= "object" and vtype ~= "array" and not under_bit_tree(json_key, json_text) then
        local row = select(1, json_key:range())
        local name = strip_quotes(json_text(json_key))
        local value = json_text(json_value)
        if #value > JSON_VALUE_MAX then
          value = value:sub(1, JSON_VALUE_MAX) .. "…"
        end

        table.insert(items, {
          text = string.format("%s: %s", name, value),
          kind = "field",
          filename = vim.api.nvim_buf_get_name(bufnr),
          lnum = row + 1,
        })
      end

    -- Blueprint module: type plus the module's name when it has one,
    -- anchored at the type so the jump lands on the module definition.
    elseif bp_type then
      local row = select(1, bp_type:range())
      local module_type = vim.treesitter.get_node_text(bp_type, bufnr)
      local module = bp_type:parent()
      local module_name = module and bp_module_name(module, bufnr) or nil

      local text
      if module_name and module_name ~= "" then
        text = string.format("%s  %s: %s", ICONS.module, module_type, module_name)
      else
        text = string.format("%s  %s", ICONS.module, module_type)
      end

      table.insert(items, {
        text = text,
        kind = "module",
        filename = vim.api.nvim_buf_get_name(bufnr),
        lnum = row + 1,
      })

    -- Blueprint top-level variable assignment (e.g. subdirs, cflags list).
    elseif bp_var then
      local row = select(1, bp_var:range())

      table.insert(items, {
        text = string.format("%s  %s", ICONS.variable, vim.treesitter.get_node_text(bp_var, bufnr)),
        kind = "variable",
        filename = vim.api.nvim_buf_get_name(bufnr),
        lnum = row + 1,
      })

    -- Makefile top-level variable assignment. Module-scoped LOCAL_* variables
    -- belong to the module rows, so they are left out.
    elseif mk_var then
      local name = vim.treesitter.get_node_text(mk_var, bufnr)
      if not name:match("^LOCAL_") then
        table.insert(items, {
          text = string.format("%s  %s", ICONS.variable, name),
          kind = "variable",
          filename = vim.api.nvim_buf_get_name(bufnr),
          lnum = select(1, mk_var:range()) + 1,
        })
      end

    -- Plain unified diff: prefer the new-side path, except for deletions
    -- where `+++` is /dev/null and the old side names the real file.
    elseif diff_new then
      local node = diff_new
      local text = vim.treesitter.get_node_text(node, bufnr)
      if text == "/dev/null" and diff_old then
        node = diff_old
        text = vim.treesitter.get_node_text(node, bufnr)
      end

      table.insert(items, {
        text = string.format("%s  %s", ICONS.label, diff_file_path(text)),
        kind = "label",
        filename = vim.api.nvim_buf_get_name(bufnr),
        lnum = select(1, node:range()) + 1,
      })

    -- normal symbol
    elseif fallback_node and fallback_capture then
      local row = select(1, fallback_node:range())
      -- A block the grammar failed to parse shows up as rules made of its
      -- body words; drop those, scan_make_defines covers the block itself.
      if not (make_body and make_body[row + 1]) then
        local text = vim.treesitter.get_node_text(fallback_node, bufnr)
        if lang == "diff" and fallback_capture == "label" then
          text = diff_file_path(text)
        end
        local icon = ICONS[fallback_capture] or ICONS.default

        table.insert(items, {
          text = string.format("%s  %s", icon, text),
          kind = fallback_capture,
          filename = vim.api.nvim_buf_get_name(bufnr),
          lnum = row + 1,
        })
      end
    end
  end

  -- Merge the scanned defines with the tree-sitter rules and restore document
  -- order, which both the cursor-relative default selection and Telescope's
  -- ascending display rely on.
  if lang == "make" then
    vim.list_extend(items, make_items)
    table.sort(items, function(a, b)
      return a.lnum < b.lnum
    end)
  end

  return items
end

function M.show_functions_telescope()
  local bufnr = vim.api.nvim_get_current_buf()
  local ft = vim.bo[bufnr].filetype
  local filename = vim.api.nvim_buf_get_name(bufnr)

  -- HIDL (.hal) has no Treesitter grammar here, so its entries are scanned
  -- from the buffer. Check the extension as well, so a buffer whose filetype
  -- was set by hand (e.g. `set ft=java`) still gets an outline.
  local is_hal = ft == "hal" or filename:lower():match("%.hal$") ~= nil
  local lang = is_hal and "hal" or (LANG_MAP[ft] or ft)

  if not lang then
    vim.notify("Unsupported filetype: " .. ft, vim.log.levels.WARN)
    return
  end

  local items
  if is_hal then
    items = scan_hal(bufnr)
  else
    items = collect_treesitter_items(bufnr, lang)
    if not items then
      return
    end
  end

  local previewers = require("telescope.previewers")

  if vim.tbl_isempty(items) then
    vim.notify("No symbols found", vim.log.levels.INFO)
    return
  end

  -- Start on the symbol at or just above the cursor (last entry with
  -- lnum <= cursor line). Falls back to the first entry when the cursor is
  -- above every capture.
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
  local default_selection_index = 1
  local best_lnum = -1
  for i, item in ipairs(items) do
    if item.lnum <= cursor_line and item.lnum >= best_lnum then
      best_lnum = item.lnum
      default_selection_index = i
    end
  end

  -- Telescope applies default_selection_index, then resets the results
  -- window scroll. Re-center the current entry after each empty-prompt
  -- complete so it stays in view past the first page.
  local function scroll_to_default(picker)
    if picker.closed or not picker.manager or not picker.results_win then
      return
    end
    if not vim.api.nvim_win_is_valid(picker.results_win) then
      return
    end

    local prompt = ""
    if picker.prompt_bufnr and vim.api.nvim_buf_is_valid(picker.prompt_bufnr) then
      local ok, value = pcall(function()
        return picker:_get_prompt()
      end)
      if ok then
        prompt = value or ""
      end
    end
    if prompt ~= "" then
      return
    end

    local num_results = picker.manager:num_results()
    if num_results < 1 then
      return
    end

    local index = math.min(default_selection_index, num_results)
    local row = picker:get_row(index)
    picker:set_selection(row)

    local win = picker.results_win
    local height = vim.api.nvim_win_get_height(win)
    local line_count = vim.api.nvim_buf_line_count(picker.results_bufnr)
    local lnum = row + 1
    local max_topline = math.max(1, line_count - height + 1)
    -- Center the current entry as much as the window allows. Near either
    -- end of the buffer it naturally shifts toward the edge.
    local topline = lnum - math.floor(height / 2)
    topline = math.max(1, math.min(topline, max_topline))
    pcall(vim.api.nvim_win_call, win, function()
      vim.fn.winrestview({ lnum = lnum, topline = topline, leftcol = 0 })
    end)
  end

  pickers.new({}, {
    prompt_title = lang:upper() .. " Outline",
    default_selection_index = default_selection_index,
    -- Top→bottom: first capture at the top, matching document order.
    sorting_strategy = "ascending",
    on_complete = {
      function(picker)
        -- Run after Telescope's own post-complete cursor reset (and any
        -- immediate empty-prompt refresh from entering insert mode).
        vim.schedule(function()
          vim.schedule(function()
            scroll_to_default(picker)
          end)
        end)
      end,
    },
    layout_strategy = "horizontal",
    layout_config = {
      width = 0.9,
      height = 0.95,
      preview_width = 0.55,
      prompt_position = "top",
    },
    finder = finders.new_table {
      results = items,
      entry_maker = function(entry)
        return {
          value = entry,
          display = entry.text,
          ordinal = entry.kind .. " " .. entry.text,
          filename = entry.filename or vim.api.nvim_buf_get_name(bufnr),
          lnum = entry.lnum,
          col = 1,
        }
      end,
    },
    sorter = conf.generic_sorter({}),
    previewer = previewers.new_buffer_previewer({
      define_preview = function(self, entry)
        local preview_bufnr = self.state.bufnr
        local filename = entry.filename or entry.path
        
        local lines
        if filename and filename ~= "" then
          -- Create a temporary buffer for the source file
          local source_bufnr = vim.fn.bufadd(filename)
          vim.fn.bufload(source_bufnr)
          lines = vim.api.nvim_buf_get_lines(source_bufnr, 0, -1, false)
        else
          -- Buffer has no real file (e.g. fugitive gdiff, quickfix, etc.)
          -- Use the current buffer's content directly
          lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        end
    
        -- Put them into preview buffer
        vim.api.nvim_buf_set_lines(preview_bufnr, 0, -1, false, lines)
    
        vim.bo[preview_bufnr].bufhidden = "wipe"
        vim.bo[preview_bufnr].swapfile = false
    
        -- Prefer the source buffer's filetype: the preview shows that buffer's
        -- content, and matching on the path alone misses content-detected
        -- filetypes (asm, shebang scripts) and unnamed buffers. Those came
        -- back with an empty filetype and no Treesitter highlighting.
        local ft = vim.bo[bufnr].filetype
        if ft == "" then
          ft = vim.filetype.match({ buf = bufnr })
        end
        if not ft and filename then
          -- vim.filetype.match returns nil for fugitive:// URLs (no real file extension).
          if filename:match("^fugitive://") then
            -- Fugitive diff buffers display diff content, so always use 'diff' filetype
            -- for proper diff syntax highlighting in the preview.
            ft = "diff"
          else
            -- Extract the underlying file path from fugitive:// URLs to detect the filetype.
            local real_path = filename
            -- fugitive:///path/.git//HASH <file> → extract <file> part
            real_path = filename:gsub("^fugitive://", "")
              :gsub("/.git//[^/]*", "")
              :gsub("^/", "")
            if real_path and real_path ~= "" then
              ft = vim.filetype.match({ filename = real_path })
            end
          end
        end
        if ft and ft ~= "" then
          -- Resolve through LANG_MAP so the preview buffer's filetype matches
          -- the Treesitter language (e.g. 'git' → 'diff', 'cpp' → 'cpp', etc.)
          -- This ensures syntax highlighting uses the correct highlight file.
          local preview_lang = LANG_MAP[ft] or ft
          vim.bo[preview_bufnr].filetype = preview_lang
        end
    
        vim.schedule(function()
          if vim.api.nvim_win_is_valid(self.state.winid) then
            local line_count = vim.api.nvim_buf_line_count(preview_bufnr)
            local target_line = math.max(1, math.min(entry.lnum or 1, line_count))
    
            pcall(vim.api.nvim_win_set_cursor, self.state.winid, { target_line, 0 })
            vim.wo[self.state.winid].cursorline = true
    
            vim.api.nvim_buf_add_highlight(
              preview_bufnr,
              -1,
              "TelescopePreviewLine",
              target_line - 1,
              0,
              -1
            )
    
            vim.api.nvim_win_call(self.state.winid, function()
              vim.cmd("normal! zz")
            end)
          end
        end)
        -- Fix: Use pcall and ensure lnum is within valid bounds
        vim.schedule(function()
          if vim.api.nvim_win_is_valid(self.state.winid) then
            local line_count = vim.api.nvim_buf_line_count(bufnr)
            local target_line = math.max(1, math.min(entry.lnum, line_count))
            
            pcall(vim.api.nvim_win_set_cursor, self.state.winid, { target_line, 0 })
            
            -- Center the view
            vim.api.nvim_win_call(self.state.winid, function()
              vim.cmd("normal! zz")
            end)
          end
        end)
    
        -- Apply Treesitter syntax highlighting on the preview buffer
        vim.schedule(function()
          if vim.api.nvim_win_is_valid(self.state.winid) then
            local preview_ft = vim.bo[preview_bufnr].filetype
            if preview_ft and preview_ft ~= "" then
              -- Use the preview buffer's own filetype for Treesitter, not the original buffer's lang
              local preview_lang = LANG_MAP[preview_ft] or preview_ft
              local ok, err = pcall(vim.treesitter.start, preview_bufnr, preview_lang)
              if not ok then
                -- Don't swallow this silently: an empty/unknown language here
                -- is why the preview used to render as plain text.
                vim.notify("Preview highlight failed: " .. tostring(err), vim.log.levels.DEBUG)
              end
            end
          end
        end)
      end,
    }),
    attach_mappings = function(prompt_bufnr)
      actions.select_default:replace(function()
        local selection = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        vim.api.nvim_win_set_cursor(0, { selection.lnum, 0 })
      end)
      return true
    end,
  }):find()
end

---------------------------------------------------------------------
-- User command
---------------------------------------------------------------------
vim.api.nvim_create_user_command(
  "ShowFunctionsTelescope",
  M.show_functions_telescope,
  { desc = "Treesitter outline (functions / structs / classes / headings)" }
)

return M
