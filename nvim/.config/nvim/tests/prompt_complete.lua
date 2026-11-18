-- Tests for lua/plugins/prompt_complete.lua (prompt-writing completion for
-- pi Ctrl+g / kickoff buffers).
--
-- Run with the user config loaded so the plugin is set up:
--
--   nvim --headless -c "luafile tests/prompt_complete.lua"
--
-- or via the Makefile:
--
--   make test-prompt
--
-- Exits non-zero (cquit) if any assertion fails.

local pc = require("plugins.prompt_complete")

local passed, failed = 0, 0
local function ok(name)
  passed = passed + 1
  io.stderr:write(("  ok   %s\n"):format(name))
end
local function err(name, detail)
  failed = failed + 1
  io.stderr:write(("  FAIL %s\n       %s\n"):format(name, detail))
end
local function check(name, cond, detail)
  if cond then ok(name) else err(name, detail or "condition false") end
end

local function mkdirp(path) vim.fn.mkdir(path, "p") end
local function writefile(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile(vim.split(content, "\n"), path)
end
local function readfile(path) return table.concat(vim.fn.readfile(path), "\n") end
local function contains(list, value, field)
  for _, v in ipairs(list) do
    if v[field or 1] == value then return true end
  end
  return false
end

-- Clean slate for fixtures
vim.fn.delete("/tmp/pc-prompt-test", "rf")

--------------------------------------------------------------------------------
-- 1. Token parsing
--------------------------------------------------------------------------------
local parse_cases = {
  { "@ mid-line", "look at @wo", { trigger = "@", query = "wo", col = 8 } },
  { "@ empty query", "see @", { trigger = "@", query = "", col = 4 } },
  { "@ after (", "(@path", { trigger = "@", query = "path", col = 1 } },
  { "@ after [", "[@path", { trigger = "@", query = "path", col = 1 } },
  { "@ after backtick", "`@path", { trigger = "@", query = "path", col = 1 } },
  { "@ with slashes", "see @~/workspace/gl/", { trigger = "@", query = "~/workspace/gl/", col = 4 } },
  { "@ non-ASCII prefix (byte col)", "héllo @a", { trigger = "@", query = "a", col = 7 } },
  { "@ glued to a word is not a token", "email@host", nil },
  { "# mid-line", "review #3601", { trigger = "#", query = "3601", col = 7 } },
  { "# empty query", "see #", { trigger = "#", query = "", col = 4 } },
  { "# after paren", "(#3601", { trigger = "#", query = "3601", col = 1 } },
  { "# heading at BOL is not a token", "#3601", nil },
  { "# indented heading is not a token", "  #", nil },
  { "$ mid-line", "task $improve-kickoff-not-k90gs", { trigger = "$", query = "improve-kickoff-not-k90gs", col = 5 } },
  { "$ empty query", "task $", { trigger = "$", query = "", col = 5 } },
  { "$HOME is not a task token", "$HOME", nil },
  { "$-dash-first is not a task token", "$-x", nil },
  { "$ glued to a word is not a token", "a$b", nil },
  { "% mid-line", "use %review", { trigger = "%", query = "review", col = 4 } },
  { "% empty query at BOL", "%", { trigger = "%", query = "", col = 0 } },
  { "100% is not a token", "100%", nil },
  { "no trigger", "hello world", nil },
}
for _, c in ipairs(parse_cases) do
  local name, pre, expected = c[1], c[2], c[3]
  local got = pc._parse_token(pre)
  local good = false
  if expected == nil then
    good = got == nil
  else
    good = got ~= nil
      and got.trigger == expected.trigger
      and got.query == expected.query
      and got.col == expected.col
  end
  check("parse: " .. name, good, ("got %s"):format(vim.inspect(got)))
end

--------------------------------------------------------------------------------
-- 2. Temp-dir detection
--------------------------------------------------------------------------------
check("temp: /tmp", pc._is_temp_dir("/tmp"))
check("temp: /tmp/ with trailing slash", pc._is_temp_dir("/tmp/"))
check("temp: below /private/tmp", pc._is_temp_dir("/private/tmp/tasks/kickoff/x/request.md"))
if vim.env.TMPDIR and vim.env.TMPDIR ~= "" then
  check("temp: below $TMPDIR", pc._is_temp_dir(vim.env.TMPDIR .. "/pi-editor-abcd"))
end
check("temp: /tmpfoo is not temp", not pc._is_temp_dir("/tmpfoo"))
check("temp: home is not temp", not pc._is_temp_dir("/Users/tomas/workspace/gl/work"))

--------------------------------------------------------------------------------
-- 3. '@' mixing with stubbed zoxide + fd data
--------------------------------------------------------------------------------
local zox_stub = {
  { score = 500, path = "/Users/tomas/workspace/gl/work" },
  { score = 50, path = "/Users/tomas/private/notes" },
}
local files_stub = {
  { path = "work-notes.md", dir = false },
  { path = "doc", dir = true },
  { path = "notes/ideas.md", dir = false },
}
local at_ctx = function(query, cwd)
  return {
    trigger = "@", query = query, cwd = cwd,
    data = { zoxide = zox_stub, files = files_stub },
  }
end

local empty = pc._complete({
  trigger = "@", query = "", cwd = "/Users/tomas/workspace/gl/work",
  data = { zoxide = zox_stub },
  -- bare @ lists top-level cwd entries straight from the directory
  list_dir = function(_)
    return {
      { name = "work-notes.md", dir = false },
      { name = "doc", dir = true },
    }
  end,
})
check("@ empty: zoxide first, then top-level cwd entries",
  #empty == 4
    and empty[1].text == "@~/workspace/gl/work/"
    and empty[2].text == "@~/private/notes/"
    and empty[3].text == "@work-notes.md"
    and empty[4].text == "@doc/",
  ("got %s"):format(vim.inspect(empty)))

-- bare @ hides .git always, and gitignored names when the fd cache knows the tree
local filtered = pc._complete({
  trigger = "@", query = "", cwd = "/Users/tomas/workspace/gl/work",
  data = { zoxide = {}, files = { { path = "doc", dir = true }, { path = "doc/a.md", dir = false } } },
  list_dir = function(_)
    return {
      { name = ".git", dir = true },
      { name = "node_modules", dir = true },
      { name = "doc", dir = true },
    }
  end,
})
check("@ empty: .git and gitignored entries hidden",
  #filtered == 1 and filtered[1].text == "@doc/",
  ("got %s"):format(vim.inspect(filtered)))
local no_fd = pc._complete({
  trigger = "@", query = "", cwd = "/Users/tomas/workspace/gl/work",
  data = { zoxide = {} },
  list_dir = function(_) return { { name = ".git", dir = true }, { name = "doc", dir = true } } end,
})
check("@ empty: .git hidden without fd cache",
  #no_fd == 1 and no_fd[1].text == "@doc/",
  ("got %s"):format(vim.inspect(no_fd)))

local mixed = pc._complete(at_ctx("notes", "/Users/tomas/workspace/gl/work"))
check("@ mix: all three sources matched",
  contains(mixed, "@~/private/notes/", "text")
    and contains(mixed, "@work-notes.md", "text")
    and contains(mixed, "@notes/ideas.md", "text"),
  ("got %s"):format(vim.inspect(mixed)))
check("@ mix: zoxide bonus ranks the zoxide dir first",
  mixed[1].text == "@~/private/notes/",
  ("got %s"):format(vim.inspect(mixed)))
check("@ mix: dir entries keep a trailing slash",
  contains(mixed, "@~/private/notes/", "text") and mixed[1].label == "notes/",
  ("first label %s"):format(vim.inspect(mixed[1] and mixed[1].label)))

--------------------------------------------------------------------------------
-- 4. '@' path continuation against a fixture dir
--------------------------------------------------------------------------------
local fix = "/tmp/pc-prompt-test/cont"
mkdirp(fix .. "/beta")
writefile(fix .. "/alpha.txt", "x")
writefile(fix .. "/beta/gamma.md", "x")
writefile(fix .. "/.hidden", "x")
-- stow-style symlinks: a dir symlink and a file symlink
os.execute(("ln -sfn %s %s"):format(fix .. "/beta", fix .. "/linked-dir"))
os.execute(("ln -sf %s %s"):format(fix .. "/alpha.txt", fix .. "/linked-file"))

local cont_all = pc._complete({ trigger = "@", query = fix .. "/", cwd = "/Users/tomas", data = {} })
check("@ cont: lists all entries (dotfiles included)",
  contains(cont_all, "@" .. fix .. "/alpha.txt", "text")
    and contains(cont_all, "@" .. fix .. "/beta/", "text")
    and contains(cont_all, "@" .. fix .. "/.hidden", "text"),
  ("got %s"):format(vim.inspect(cont_all)))
check("@ cont: dir symlinks listed as dirs (stow layout)",
  contains(cont_all, "@" .. fix .. "/linked-dir/", "text")
    and contains(cont_all, "@" .. fix .. "/linked-file", "text")
    and not contains(cont_all, "@" .. fix .. "/linked-file/", "text"),
  ("got %s"):format(vim.inspect(cont_all)))

local cont_fuzzy = pc._complete({ trigger = "@", query = fix .. "/be", cwd = "/Users/tomas", data = {} })
check("@ cont: fuzzy-filters by the part after the last /",
  #cont_fuzzy == 1 and cont_fuzzy[1].text == "@" .. fix .. "/beta/",
  ("got %s"):format(vim.inspect(cont_fuzzy)))

local cont_miss = pc._complete({ trigger = "@", query = fix .. "/nope", cwd = "/Users/tomas", data = {} })
check("@ cont: no match is empty", #cont_miss == 0, ("got %s"):format(vim.inspect(cont_miss)))

local cont_home = pc._complete({ trigger = "@", query = "~/workspace/gl/wo", cwd = "/tmp", data = {} })
check("@ cont: ~ still resolves when cwd is temp",
  contains(cont_home, "@~/workspace/gl/work/", "text"),
  ("got %d items: %s"):format(#cont_home, vim.inspect(cont_home)))

local cont_rel = pc._complete({ trigger = "@", query = "workspace/gl/wo", cwd = "/Users/tomas", data = {} })
check("@ cont: relative dir resolves against cwd",
  contains(cont_rel, "@workspace/gl/work/", "text"),
  ("got %d items"):format(#cont_rel))

local cont_rel_tmp = pc._complete({ trigger = "@", query = "cont/", cwd = "/tmp", data = {} })
check("@ cont: relative dir disabled when cwd is temp", #cont_rel_tmp == 0,
  ("got %s"):format(vim.inspect(cont_rel_tmp)))

--------------------------------------------------------------------------------
-- 4b. '@' fd file source: real fetch_files on the fixture (no //, dir flags)
--------------------------------------------------------------------------------
writefile("/tmp/pc-prompt-test/todo.md", "placeholder until section 6 rewrites it")
local fetched = nil
pc._fetch_files("/tmp/pc-prompt-test", function(f) fetched = f end)
check("@ files: real fd run returns",
  vim.wait(5000, function() return fetched ~= nil end),
  "fetch_files did not call back")
local fetched_ok = fetched ~= nil
if fetched_ok then
  local no_doubleslash = true
  local no_trailing = true
  local has_dir, has_file = false, false
  for _, f in ipairs(fetched) do
    if f.path:find("/$") or ("@" .. f.path .. (f.dir and "/" or "")):find("//") then
      no_doubleslash = false
    end
    if f.path:find("//") then no_trailing = false end
    if f.path == "cont" and f.dir == true then has_dir = true end
    if f.path == "cont/alpha.txt" and f.dir == false then has_file = true end
  end
  check("@ files: paths have no trailing / and compose without //",
    no_doubleslash and no_trailing,
    ("got %s"):format(vim.inspect(fetched)))
  check("@ files: directories flagged (fd's trailing / stripped)",
    has_dir and has_file,
    ("got %s"):format(vim.inspect(fetched)))
end

-- bare @: top-level cwd entries come from the real directory listing, dirs
-- included with a single trailing slash
local bare = pc._complete({
  trigger = "@", query = "", cwd = "/Users/tomas",
  data = { zoxide = {} },
  list_dir = function(_) return pc._list_dir("/tmp/pc-prompt-test") end,
})
check("@ empty: top-level dirs show up via the real listing",
  contains(bare, "@cont/", "text") and contains(bare, "@todo.md", "text")
    and not contains(bare, "@cont/alpha.txt", "text"),
  ("got %s"):format(vim.inspect(bare)))
local bare_clean = true
for _, e in ipairs(bare) do
  if e.text:find("//") then bare_clean = false end
end
check("@ empty: no // in any inserted text", bare_clean,
  ("got %s"):format(vim.inspect(bare)))

--------------------------------------------------------------------------------
-- 5. '@' relative file source disabled when cwd is a temp dir
--------------------------------------------------------------------------------
local rel_off = pc._complete(at_ctx("work", "/tmp/pc-prompt-test"))
check("@ files: cwd-relative files skipped in temp cwd",
  contains(rel_off, "@~/workspace/gl/work/", "text")
    and not contains(rel_off, "@work-notes.md", "text"),
  ("got %s"):format(vim.inspect(rel_off)))

--------------------------------------------------------------------------------
-- 6. '#' frontmatter / todo.md parsing on fixtures
--------------------------------------------------------------------------------
local mrs_fix = "/tmp/pc-prompt-test/mrs/gitlab-org-lsp"
local issue_fix = "/tmp/pc-prompt-test/issues/gitlab-org"
writefile(mrs_fix .. "/3528-cli-plugin-ui-api.md", [[
---
title: "[CLI] Plugin UI API: let plugins draw tool calls"
url: https://gitlab.com/gitlab-org/editor-extensions/gitlab-lsp/-/merge_requests/4790
author: "@viktomas"
---
body
]])
writefile(issue_fix .. "/639780-auto-mode.md", [[
---
title: "Auto mode: default duo_auto_mode_enabled to on instance-wide"
url: https://gitlab.com/gitlab-org/gitlab-org/-/work_items/23670
---
body
]])
writefile("/tmp/pc-prompt-test/todo.md", [[
# GitLab TODOs

- [ ] 📋 [[Auto mode] Iteration 1: Clamping and receipts](https://gitlab.com/groups/gitlab-org/-/work_items/23670)
- [ ] 📋 [Some epic](https://gitlab.com/groups/gitlab-org/-/epics/9001)
- [ ] plain [not a gitlab link](https://example.com/issues/1)
]])

local fm = pc._read_frontmatter(mrs_fix .. "/3528-cli-plugin-ui-api.md", { "title", "url" })
check("mrs: frontmatter parsed",
  fm ~= nil and fm.title == "[CLI] Plugin UI API: let plugins draw tool calls"
    and fm.url == "https://gitlab.com/gitlab-org/editor-extensions/gitlab-lsp/-/merge_requests/4790",
  ("got %s"):format(vim.inspect(fm)))

local links = pc._parse_todo_links(readfile("/tmp/pc-prompt-test/todo.md"))
check("todo: nested-bracket title parsed",
  contains(links, "https://gitlab.com/groups/gitlab-org/-/work_items/23670", "url")
    and contains(links, "https://gitlab.com/groups/gitlab-org/-/epics/9001", "url"),
  ("got %s"):format(vim.inspect(links)))
local nested
for _, l in ipairs(links) do
  if l.url:find("work_items") then nested = l.title end
end
check("todo: title keeps inner brackets", nested == "[Auto mode] Iteration 1: Clamping and receipts",
  ("got %s"):format(vim.inspect(nested)))

local mr_ref = pc._classify_ref("feat(todo): expose group.full_path", "https://gitlab.com/gitlab-org/cli/-/merge_requests/3255")
check("mrs: MR label and link text",
  mr_ref ~= nil and mr_ref.label == "!3255 feat(todo): expose group.full_path"
    and mr_ref.text == "[feat(todo): expose group.full_path](https://gitlab.com/gitlab-org/cli/-/merge_requests/3255)"
    and mr_ref.detail == "gitlab-org/cli",
  ("got %s"):format(vim.inspect(mr_ref)))
local wi_ref = pc._classify_ref("Auto mode", "https://gitlab.com/groups/gitlab-org/-/work_items/23670")
check("mrs: group work-item classified as issue with group stripped",
  wi_ref ~= nil and wi_ref.label == "#23670 Auto mode" and wi_ref.detail == "gitlab-org",
  ("got %s"):format(vim.inspect(wi_ref)))
local esc_ref = pc._classify_ref("[CLI] Plugin UI API", "https://gitlab.com/gitlab-org/gitlab-lsp/-/merge_requests/4790")
check("mrs: brackets escaped in link text",
  esc_ref ~= nil and esc_ref.text == "[\\[CLI\\] Plugin UI API](https://gitlab.com/gitlab-org/gitlab-lsp/-/merge_requests/4790)",
  ("got %s"):format(vim.inspect(esc_ref)))
check("mrs: non-GitLab link rejected",
  pc._classify_ref("title", "https://example.com/issues/1") == nil)
check("mrs: epic labeled with &",
  pc._classify_ref("Some epic", "https://gitlab.com/groups/gitlab-org/-/epics/9001").label == "&9001 Some epic")

local hash_items = pc._complete({
  trigger = "#", query = "plugin ui api", cwd = "/tmp", data = { mrs = {
    { label = "!4790 [CLI] Plugin UI API", detail = "gitlab-org/gitlab-lsp", text = "[x](y)" },
    { label = "#23670 Auto mode", detail = "gitlab-org", text = "[z](w)" },
  } },
})
check("mrs: fuzzy match on the label",
  #hash_items == 1 and hash_items[1].label == "!4790 [CLI] Plugin UI API",
  ("got %s"):format(vim.inspect(hash_items)))

--------------------------------------------------------------------------------
-- 7. '$' tasks and '%' skills from injected data
--------------------------------------------------------------------------------
local task_items = pc._complete({
  trigger = "$", query = "improve kickoff", cwd = "/tmp", data = { tasks = {
    { id = "improve-kickoff-not-k90gs", name = "Improve kickoff notification detail", status = "doing" },
    { id = "other-task-xxxxxx", name = "Something else", status = "doing" },
  } },
})
check("tasks: id + name matched, $id inserted",
  #task_items == 1
    and task_items[1].label == "$improve-kickoff-not-k90gs"
    and task_items[1].text == "$improve-kickoff-not-k90gs"
    and task_items[1].detail == "[doing] Improve kickoff notification detail",
  ("got %s"):format(vim.inspect(task_items)))

local skill_items = pc._complete({
  trigger = "%", query = "rev", cwd = "/tmp", data = { skills = {
    { name = "review", description = "Review changes" },
    { name = "web-search", description = "Search the web" },
  } },
})
check("skills: bare name inserted, description as detail",
  #skill_items == 1 and skill_items[1].label == "%review"
    and skill_items[1].text == "review" and skill_items[1].detail == "Review changes",
  ("got %s"):format(vim.inspect(skill_items)))

--------------------------------------------------------------------------------
-- 8. End-to-end: prompt.md buffer gets the server, completion items are right
--------------------------------------------------------------------------------
local e2e_dir = "/tmp/pc-prompt-test/e2e/pi-editor-test"
writefile(e2e_dir .. "/prompt.md", "héllo @wo\nplain text\n")

-- Deterministic data: prefill the zoxide cache; lcd to a temp dir so the
-- cwd-relative file source (and project skill dirs) are skipped.
pc._set_cache(pc._key_zoxide, zox_stub)
vim.cmd("lcd /tmp/pc-prompt-test/e2e")
vim.cmd("edit " .. e2e_dir .. "/prompt.md")

local attached_e2e = vim.wait(5000, function()
  return #vim.lsp.get_clients({ bufnr = 0, name = "prompt_complete" }) > 0
end)
check("e2e: prompt_complete client attached", attached_e2e,
  "no prompt_complete client on " .. e2e_dir .. "/prompt.md")
check("e2e: gowl still attaches",
  vim.wait(5000, function() return #vim.lsp.get_clients({ bufnr = 0, name = "gowl" }) > 0 end),
  "no gowl client")
check("e2e: effective completeopt in this buffer has no 'fuzzy' (and is set locally)",
  not vim.o.completeopt:find("fuzzy", 1, true) and vim.bo.completeopt ~= "",
  ("effective = %s, local = %s"):format(vim.o.completeopt, vim.bo.completeopt))
check("e2e: other buffers keep 'fuzzy' (completeopt is buffer-local)",
  vim.go.completeopt:find("fuzzy", 1, true) ~= nil,
  ("global completeopt = %s"):format(vim.go.completeopt))

-- :e! reloads the buffer: autocmds must not stack
local prompt_buf = vim.fn.bufadd(e2e_dir .. "/prompt.md")
vim.cmd("edit! " .. e2e_dir .. "/prompt.md")
local n_completedone = 0
for _, a in ipairs(vim.api.nvim_get_autocmds({ group = "prompt_complete_buf", buffer = 0 })) do
  if a.event == "CompleteDone" then n_completedone = n_completedone + 1 end
end
check("e2e: :e! does not stack buffer autocmds", n_completedone == 1,
  ("%d CompleteDone autocmds"):format(n_completedone))
check("e2e: reloaded buffer still attached",
  #vim.lsp.get_clients({ bufnr = 0, name = "prompt_complete" }) > 0,
  "client lost after :e!")

-- token 'héllo @wo': '@' is at byte column 7, cursor at byte column 10
local params = {
  textDocument = { uri = vim.uri_from_bufnr(0) },
  position = { line = 0, character = 10 },
}
local results = vim.lsp.buf_request_sync(0, "textDocument/completion", params, 5000)
local result
for cid, r in pairs(results or {}) do
  local client = vim.lsp.get_client_by_id(cid)
  if client and client.name == "prompt_complete" then result = r.result end
end
check("e2e: completion result returned", result ~= nil, "no result from prompt_complete")
if result then
  local items = result.items or {}
  check("e2e: isIncomplete true with a token", result.isIncomplete == true)
  check("e2e: items returned", #items > 0, "empty items")
  local first = items[1]
  check("e2e: item text/label for the zoxide dir",
    first.textEdit.newText == "@~/workspace/gl/work/" and first.label == "work/",
    ("got %s"):format(vim.inspect(first)))
  check("e2e: textEdit range starts at the trigger byte column",
    first.textEdit.range.start.line == 0 and first.textEdit.range.start.character == 7,
    ("got %s"):format(vim.inspect(first.textEdit.range.start)))
  check("e2e: textEdit range ends at the cursor byte column",
    first.textEdit.range["end"].line == 0 and first.textEdit.range["end"].character == 10,
    ("got %s"):format(vim.inspect(first.textEdit.range["end"])))
  check("e2e: filterText is the typed token", first.filterText == "@wo",
    ("got %s"):format(vim.inspect(first.filterText)))
  check("e2e: sortText is the zero-padded rank", first.sortText == "0001",
    ("got %s"):format(vim.inspect(first.sortText)))
  check("e2e: no snippet kind / insertTextFormat (snippet trap)",
    first.kind == nil and first.insertTextFormat == nil,
    ("got kind=%s insertTextFormat=%s"):format(vim.inspect(first.kind), vim.inspect(first.insertTextFormat)))
end

-- No token under the cursor: isIncomplete=false, no items, no edit range
local no_tok = vim.lsp.buf_request_sync(0, "textDocument/completion", {
  textDocument = { uri = vim.uri_from_bufnr(0) },
  position = { line = 1, character = 11 },
}, 5000)
local no_tok_result
for cid, r in pairs(no_tok or {}) do
  local client = vim.lsp.get_client_by_id(cid)
  if client and client.name == "prompt_complete" then no_tok_result = r.result end
end
check("e2e: no token -> isIncomplete false, no items",
  no_tok_result ~= nil and no_tok_result.isIncomplete == false
    and #no_tok_result.items == 0 and no_tok_result.itemDefaults == nil,
  ("got %s"):format(vim.inspect(no_tok_result)))

-- CompleteDone on an accepted '/'-ending item from this server re-triggers
local client = vim.lsp.get_clients({ bufnr = 0, name = "prompt_complete" })[1]
if client then
  local called = false
  local orig = MiniCompletion.complete_twostage
  MiniCompletion.complete_twostage = function() called = true end
  pc._on_complete_done(0, {
    word = "@~/workspace/gl/work/",
    user_data = { lsp = { item = {
      client_id = client.id,
      textEdit = { newText = "@~/workspace/gl/work/" },
    } } },
  })
  vim.wait(200, function() return called end)
  MiniCompletion.complete_twostage = orig
  check("e2e: CompleteDone re-triggers completion after a directory item", called)

  called = false
  MiniCompletion.complete_twostage = function() called = true end
  pc._on_complete_done(0, {
    word = "@~/workspace/gl/work/x.md",
    user_data = { lsp = { item = {
      client_id = client.id,
      textEdit = { newText = "@~/workspace/gl/work/x.md" },
    } } },
  })
  pc._on_complete_done(0, {
    word = "someone-elses/",
    user_data = { lsp = { item = {
      client_id = client.id + 1000,
      textEdit = { newText = "someone-elses/" },
    } } },
  })
  vim.wait(100, function() return called end)
  MiniCompletion.complete_twostage = orig
  check("e2e: no re-trigger for files or other clients' items", not called)
else
  err("e2e: CompleteDone tests", "no prompt_complete client")
end

-- :PromptComplete attaches manually to a non-prompt buffer
local scratch = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(scratch)
vim.cmd("PromptComplete")
check(":PromptComplete attaches manually",
  #vim.lsp.get_clients({ bufnr = scratch, name = "prompt_complete" }) > 0,
  "not attached")
check(":PromptComplete sets buffer-local completeopt only",
  vim.bo[scratch].completeopt ~= ""
    and not vim.o.completeopt:find("fuzzy", 1, true)
    and vim.go.completeopt:find("fuzzy", 1, true) ~= nil,
  ("buf=%s global=%s"):format(
    vim.api.nvim_get_option_value("completeopt", { buf = scratch }),
    vim.go.completeopt))
-- repeated :PromptComplete must not stack the buffer autocmds either
vim.cmd("PromptComplete")
local n_repeat = 0
for _, a in ipairs(vim.api.nvim_get_autocmds({ group = "prompt_complete_buf", buffer = scratch })) do
  if a.event == "CompleteDone" then n_repeat = n_repeat + 1 end
end
check(":PromptComplete: no autocmd stacking on repeat", n_repeat == 1,
  ("%d CompleteDone autocmds"):format(n_repeat))

vim.api.nvim_buf_delete(scratch, { force = true })
vim.api.nvim_buf_delete(prompt_buf, { force = true })
check("e2e: global completeopt untouched after prompt buffers are gone",
  vim.go.completeopt:find("fuzzy", 1, true) ~= nil,
  ("global completeopt = %s"):format(vim.go.completeopt))

--------------------------------------------------------------------------------
-- Report + exit code
--------------------------------------------------------------------------------
io.stderr:write(("\n%d passed, %d failed\n"):format(passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
else
  vim.cmd("qall!")
end
