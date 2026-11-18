-- Completion for prompt-writing buffers (pi's Ctrl+g `prompt.md` and kickoff
-- `request.md`): an in-process Lua LSP server so mini.completion picks the
-- items up without a new plugin.
--
--   @  zoxide dirs mixed with cwd-relative files/dirs, and path continuation
--      after a `/` in the query (`@~/workspace/gl/`, `@rel/dir/`, `@rel/file`)
--   #  GitLab MRs and issues from the work repo snapshots -> [title](url)
--   $  tasks (`task list --json`) -> $task-id
--   %  skills (SKILL.md frontmatter) -> bare skill name
--
-- The server does the fuzzy filtering/ranking (vim.fn.matchfuzzypos) and
-- answers with `filterText` = the typed token and `sortText` = zero-padded
-- rank so mini.completion (prefix filtersort once 'fuzzy' is dropped from
-- 'completeopt') keeps this order.  Positions are advertised as UTF-8, which
-- on this Neovim means request columns arrive as byte offsets — exactly what
-- mini.completion expects (it never converts encodings).

local M = {}

-- Constants -------------------------------------------------------------------

local HOME = vim.env.HOME or ''
local WORK_REPO = vim.fs.normalize('~/workspace/gl/work')
local MAX_ITEMS = 30

local TRIGGERS = { '@', '#', '$', '%', '/' }

-- Key builders for the caches (exposed via M._set_cache for tests).
local KEY_ZOXIDE = 'zoxide'
local KEY_MRS = 'mrs'
local KEY_TASKS = 'tasks'
local function key_files(cwd) return 'files:' .. cwd end
local function key_skills(cwd) return 'skills:' .. cwd end

local TTL = { zoxide = 60, files = 30, mrs = 120, tasks = 30, skills = 60 }

-- zoxide paths (home-contracted) that are never useful in a prompt: they top
-- the score list and drown out project dirs in a bare `@`.
local ZOX_DENYLIST = { ['~/google-cloud-sdk'] = true }

-- Buffer path patterns: pi Ctrl+g lives under $TMPDIR (…/pi-editor-XXX/),
-- kickoff under /tmp(=/private/tmp)/tasks/kickoff/<stamp>/.
local BUF_PATTERNS = {
  '/pi%-editor%-[^/]+/prompt%.md$',
  '^/private/tmp/tasks/kickoff/[^/]+/request%.md$',
  '^/tmp/tasks/kickoff/[^/]+/request%.md$',
}

-- Token parsing ---------------------------------------------------------------

local TRIGGER_SPECS = {
  { trigger = '@', pattern = '()@([^%s]*)$' },
  { trigger = '#', pattern = '()#([^%s#]*)$' },
  { trigger = '$', pattern = '()%$([%l%d-]*)$' },
  { trigger = '%', pattern = '()%%([%w_:-]*)$' },
}

--- Parse the completion token ending at the cursor.
--- @param pre string line text before the cursor (up to the cursor byte)
--- @return table|nil { trigger: string, query: string, col: number } where
---   `col` is the 0-based byte column of the trigger character, or nil when
---   there is no token under the cursor.
function M._parse_token(pre)
  if type(pre) ~= 'string' or pre == '' then return nil end
  for _, spec in ipairs(TRIGGER_SPECS) do
    local pos, query = pre:match(spec.pattern)
    if pos then
      -- trigger must be at line start or after whitespace / ( / [ / `
      if pos > 1 and not pre:sub(pos - 1, pos - 1):match('[%s%(%[%`]') then goto continue end
      -- '#' opening a markdown heading (first non-blank char) is not a token
      if spec.trigger == '#' and pre:sub(1, pos - 1):match('^%s*$') then goto continue end
      -- task ids are lowercase-first: `$-x` is not a task token
      if spec.trigger == '$' and query:sub(1, 1) == '-' then goto continue end
      do
        return { trigger = spec.trigger, query = query, col = pos - 1 }
      end
    end
    ::continue::
  end
  return nil
end

-- Temp-dir detection ----------------------------------------------------------

local function strip_slashes(path) return (path:gsub('/+$', '')) end

--- True when `path` is /tmp, /private/tmp, $TMPDIR or anything below them
--- (both sides resolved, so symlinked /tmp -> /private/tmp is handled).
function M._is_temp_dir(path)
  if type(path) ~= 'string' or path == '' then return false end
  local p = strip_slashes(vim.fs.normalize(vim.fn.resolve(path)))
  local roots = { '/tmp', '/private/tmp' }
  if vim.env.TMPDIR and vim.env.TMPDIR ~= '' then
    roots[#roots + 1] = strip_slashes(vim.fn.resolve(vim.env.TMPDIR))
  end
  for _, r in ipairs(roots) do
    if p == r or vim.startswith(p, r .. '/') then return true end
  end
  return false
end

-- Fuzzy ranking ---------------------------------------------------------------

--- Rank candidates ({ fuzzy, entry, bonus? }) by `query` with
--- `vim.fn.matchfuzzypos`; ties prefer the shorter fuzzy text, then input
--- order.  Empty query keeps source order.  Returns entries capped at 30.
local function rank_entries(cands, query)
  if query == nil or query == '' then
    local out = {}
    for i, c in ipairs(cands) do
      if i > MAX_ITEMS then break end
      out[i] = c.entry
    end
    return out
  end
  local texts = {}
  for i, c in ipairs(cands) do texts[i] = c.fuzzy end
  -- vim.fn.matchfuzzypos returns one list: { matches, positions, scores }
  local res = vim.fn.matchfuzzypos(texts, query)
  local matches, scores = res[1], res[3]
  local by_text = {}
  for i, c in ipairs(cands) do
    by_text[c.fuzzy] = by_text[c.fuzzy] or {}
    by_text[c.fuzzy][#by_text[c.fuzzy] + 1] = i
  end
  local ranked = {}
  for j, m in ipairs(matches) do
    for _, i in ipairs(by_text[m] or {}) do
      local c = cands[i]
      ranked[#ranked + 1] = {
        score = scores[j] + (c.bonus or 0),
        len = #c.fuzzy,
        idx = i,
        entry = c.entry,
      }
    end
  end
  table.sort(ranked, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.len ~= b.len then return a.len < b.len end
    return a.idx < b.idx
  end)
  local out = {}
  for i = 1, math.min(MAX_ITEMS, #ranked) do out[i] = ranked[i].entry end
  return out
end

-- '@' source ------------------------------------------------------------------

local function contract_home(path)
  if HOME ~= '' and vim.startswith(path, HOME)
    and (path == HOME or path:sub(#HOME + 1, #HOME + 1) == '/') then
    return '~' .. path:sub(#HOME + 1)
  end
  return path
end

local function zoxide_entry(z)
  local disp = contract_home(z.path)
  return {
    label = (disp:match('[^/]+$') or disp) .. '/',
    detail = disp .. ' (zoxide)',
    text = '@' .. disp .. '/',
  }
end

local function file_entry(f)
  local suffix = f.dir and '/' or ''
  return {
    label = f.path .. suffix,
    detail = 'cwd',
    text = '@' .. f.path .. suffix,
  }
end

local function default_list_dir(dir)
  if type(dir) ~= 'string' or dir == '' then return {} end
  local out = {}
  for name, kind in vim.fs.dir(dir) do
    local is_dir
    if kind == 'directory' then
      is_dir = true
    elseif kind == 'file' then
      is_dir = false
    elseif kind == 'link' then
      -- stow makes most of ~/.config symlinks: follow them (fs_stat resolves)
      local st = vim.uv.fs_stat(dir .. '/' .. name)
      is_dir = (st ~= nil and st.type == 'directory')
    end
    if is_dir ~= nil then out[#out + 1] = { name = name, dir = is_dir } end
  end
  table.sort(out, function(a, b)
    if a.dir ~= b.dir then return a.dir end
    return a.name < b.name
  end)
  return out
end

--- (c) path continuation: query contains '/', list the directory's entries.
local function path_continuation(ctx, rel_ok)
  local q = ctx.query
  local idx = q:match('^.*()/') -- position of the last '/'
  local dir, rest = q:sub(1, idx), q:sub(idx + 1)
  local expanded
  if dir == '~' or vim.startswith(dir, '~/') then
    expanded = strip_slashes(vim.fs.normalize((HOME ~= '' and HOME or '~') .. dir:sub(2)))
  elseif vim.startswith(dir, '/') then
    expanded = strip_slashes(vim.fs.normalize(dir))
  elseif rel_ok then
    expanded = strip_slashes(vim.fs.normalize((ctx.cwd or vim.fn.getcwd()) .. '/' .. dir))
  else
    return {} -- relative paths disabled while cwd is a temp dir
  end
  local entries = (ctx.list_dir or default_list_dir)(expanded)
  local cands = {}
  for _, e in ipairs(entries) do
    cands[#cands + 1] = {
      fuzzy = e.name,
      entry = {
        label = e.name .. (e.dir and '/' or ''),
        detail = expanded,
        text = '@' .. dir .. e.name .. (e.dir and '/' or ''),
      },
    }
  end
  return rank_entries(cands, rest)
end

--- '@': zoxide (a) mixed with cwd-relative files (b); continuation (c)
--- replaces both when the query contains a '/'.
local function complete_at(ctx)
  local q = ctx.query
  local cwd = ctx.cwd or vim.fn.getcwd()
  local rel_ok = not M._is_temp_dir(cwd)
  if q:find('/', 1, true) then return path_continuation(ctx, rel_ok) end

  local zox = ctx.data.zoxide or {}
  local files = (rel_ok and ctx.data.files) or {}

  if q == '' then
    -- top zoxide dirs by score, then up to 10 top-level cwd entries, listed
    -- straight from the filesystem (fd's --max-results output is capped and
    -- its order unstable, so it can miss top-level entries)
    local out = {}
    for i = 1, math.min(20, #zox) do out[#out + 1] = zoxide_entry(zox[i]) end
    if rel_ok then
      local list_dir = ctx.list_dir or default_list_dir
      -- keep only names fd also reports (it honours .gitignore); fall back to
      -- the raw listing when the fd cache is empty (fd missing / still cold)
      local known
      if #files > 0 then
        known = {}
        for _, f in ipairs(files) do known[f.path:match('^[^/]+')] = true end
      end
      local n = 0
      for _, e in ipairs(list_dir(cwd)) do
        if e.name ~= '.git' and (not known or known[e.name]) then
          out[#out + 1] = file_entry({ path = e.name, dir = e.dir })
          n = n + 1
          if n >= 10 then break end
        end
      end
    end
    return out
  end

  local cands = {}
  for _, z in ipairs(zox) do
    local disp = contract_home(z.path)
    cands[#cands + 1] = {
      fuzzy = disp,
      bonus = 10 * math.log10(1 + (z.score or 0)),
      entry = zoxide_entry(z),
    }
  end
  for _, f in ipairs(files) do
    cands[#cands + 1] = { fuzzy = f.path, entry = file_entry(f) }
  end
  return rank_entries(cands, q)
end

-- '#' source (work repo MRs + issues) -----------------------------------------

local function read_file(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local content = f:read('*a')
  f:close()
  return content
end

--- Read YAML frontmatter keys (single-line values, quotes optional) from a
--- markdown file.  Returns a map of the found keys or nil.
local function read_frontmatter(path, keys)
  local f = io.open(path, 'r')
  if not f then return nil end
  local out = {}
  if f:read('*l') == '---' then
    for _ = 1, 30 do
      local line = f:read('*l')
      if not line or line == '---' then break end
      for _, k in ipairs(keys) do
        if out[k] == nil then
          local v = line:match('^' .. k .. ':%s*"(.*)"%s*$') or line:match('^' .. k .. ':%s*(.-)%s*$')
          if v and v ~= '' then out[k] = v:gsub('\\"', '"') end
        end
      end
    end
  end
  f:close()
  if next(out) == nil then return nil end
  return out
end

--- Parse `[title](https://…)` links from todo.md, anchoring on `](https://`
--- and scanning back to the matching `[` so nested brackets in titles work.
--- Returns { { title = …, url = … }, … } deduped by url.
function M._parse_todo_links(content)
  local links, seen = {}, {}
  local pos = 1
  while true do
    local s, e = content:find('%]%((https?://[^)]+)%)', pos)
    if not s then break end
    local url = content:sub(s + 2, e - 1)
    -- scan back from the ']' at `s` to the matching '['
    local depth, startb = 0, nil
    local j = s - 1
    while j >= 1 do
      local c = content:sub(j, j)
      if c == ']' then
        depth = depth + 1
      elseif c == '[' then
        if depth == 0 then
          startb = j
          break
        end
        depth = depth - 1
      end
      j = j - 1
    end
    if startb and not seen[url] then
      seen[url] = true
      links[#links + 1] = { title = content:sub(startb + 1, s - 1), url = url }
    end
    pos = e + 1
  end
  return links
end

--- Build a completion entry { label, detail, text } from a title + GitLab url,
--- or nil when the url is not an MR / issue / work item / epic link.
function M._classify_ref(title, url)
  if type(title) ~= 'string' or title == '' then return nil end
  if type(url) ~= 'string' or not url:match('^https?://') then return nil end
  local mr = url:match('/merge_requests/(%d+)/?$')
  local epic = url:match('/%-/epics/(%d+)/?$')
  local issue = url:match('/%-/issues/(%d+)/?$') or url:match('/%-/work_items/(%d+)/?$')
  if not (mr or epic or issue) then return nil end
  local project = url:match('^https?://[^/]+/groups/(.-)/%-/')
    or url:match('^https?://[^/]+/(.-)/%-/')
    or url:match('^https?://[^/]+/(.-)/merge_requests/')
  local label
  if mr then
    label = ('!%s %s'):format(mr, title)
  elseif epic then
    label = ('&%s %s'):format(epic, title)
  else
    label = ('#%s %s'):format(issue, title)
  end
  local escaped = title:gsub('[%[%]]', function(c) return '\\' .. c end)
  return { label = label, detail = project or url, text = ('[%s](%s)'):format(escaped, url) }
end

-- NOTE: both fetch_mrs and fetch_skills scan the filesystem synchronously
-- on the UI thread.  A cold run measures ~5 ms over the work repo's ~40
-- snapshot files + the skill dirs, which is acceptable for a prompt buffer;
-- cached for TTL.mrs / TTL.skills afterwards.
local function fetch_mrs(cb)
  local items, seen = {}, {}
  local function add_ref(title, url)
    if type(url) ~= 'string' or seen[url] then return end
    seen[url] = true
    local ref = M._classify_ref(title, url)
    if ref then items[#items + 1] = ref end
  end
  for _, sub in ipairs({ 'mrs', 'issues' }) do
    local files = vim.fs.find(
      function(name) return name:match('%.md$') end,
      { path = WORK_REPO .. '/' .. sub, limit = 2000, type = 'file' }
    )
    for _, f in ipairs(files) do
      if not f:find('/archive/', 1, true) then
        local fm = read_frontmatter(f, { 'title', 'url' })
        if fm then add_ref(fm.title, fm.url) end
      end
    end
  end
  local todo = read_file(WORK_REPO .. '/todo.md')
  if todo then
    for _, link in ipairs(M._parse_todo_links(todo)) do add_ref(link.title, link.url) end
  end
  cb(items)
end

-- '$' source (tasks) ----------------------------------------------------------

local function fetch_tasks(cb)
  if vim.fn.executable('task') == 0 then cb({}) return end
  vim.system({ 'task', 'list', '--json' }, { text = true }, function(res)
    vim.schedule(function()
      local items = {}
      if res.code == 0 and res.stdout and res.stdout ~= '' then
        local ok, arr = pcall(vim.json.decode, res.stdout)
        if ok and type(arr) == 'table' then
          local doing, todo, done = {}, {}, {}
          for _, t in ipairs(arr) do
            if type(t) == 'table' and type(t.id) == 'string' then
              local e = {
                id = t.id,
                name = t.name or t.id,
                status = t.status or '',
                recent = t.touched or t.created or '',
              }
              if e.status == 'doing' then
                doing[#doing + 1] = e
              elseif e.status == 'todo' then
                todo[#todo + 1] = e
              elseif e.status == 'done' then
                done[#done + 1] = e
              end
            end
          end
          -- keep at most the 15 most recently active done tasks
          table.sort(done, function(a, b) return a.recent > b.recent end)
          vim.list_extend(items, doing)
          vim.list_extend(items, todo)
          vim.list_extend(items, { unpack(done, 1, math.min(15, #done)) })
        end
      end
      cb(items)
    end)
  end)
end

-- '%' source (skills) ---------------------------------------------------------

local function fetch_skills(cwd, cb)
  -- project dirs first so dedupe keeps them over the global ones
  local dirs = {}
  if not M._is_temp_dir(cwd) then
    dirs[#dirs + 1] = vim.fs.normalize(cwd .. '/.pi/skills')
    dirs[#dirs + 1] = vim.fs.normalize(cwd .. '/.agents/skills')
  end
  dirs[#dirs + 1] = vim.fs.normalize('~/.pi/agent/skills')
  dirs[#dirs + 1] = vim.fs.normalize('~/.agents/skills')
  local items, seen = {}, {}
  for _, d in ipairs(dirs) do
    for name, kind in vim.fs.dir(d) do
      if kind == 'directory' then
        local fm = read_frontmatter(d .. '/' .. name .. '/SKILL.md', { 'name', 'description' })
        local sname = (fm and fm.name and fm.name ~= '') and fm.name or name
        if not seen[sname] then
          seen[sname] = true
          local desc = fm and fm.description or ''
          items[#items + 1] = { name = sname, description = desc:sub(1, 200) }
        end
      end
    end
  end
  cb(items)
end

-- Pure completion core --------------------------------------------------------

function M._complete(ctx)
  ctx = ctx or {}
  local data = ctx.data or {}
  if ctx.trigger == '@' then
    return complete_at(ctx)
  elseif ctx.trigger == '#' then
    local cands = {}
    for _, e in ipairs(data.mrs or {}) do
      cands[#cands + 1] = { fuzzy = e.label, entry = e }
    end
    return rank_entries(cands, ctx.query)
  elseif ctx.trigger == '$' then
    local cands = {}
    for _, t in ipairs(data.tasks or {}) do
      cands[#cands + 1] = {
        fuzzy = t.id .. ' ' .. (t.name or ''),
        entry = {
          label = '$' .. t.id,
          detail = ('[%s] %s'):format(t.status or '', t.name or t.id),
          text = '$' .. t.id,
        },
      }
    end
    return rank_entries(cands, ctx.query)
  elseif ctx.trigger == '%' then
    local cands = {}
    for _, s in ipairs(data.skills or {}) do
      cands[#cands + 1] = {
        fuzzy = s.name,
        entry = {
          label = '%' .. s.name,
          detail = s.description or '',
          text = s.name,
        },
      }
    end
    return rank_entries(cands, ctx.query)
  end
  return {}
end

-- Async caches ----------------------------------------------------------------

local caches = {}

--- Prefill a cache (used by tests; also the only writer besides fetches).
function M._set_cache(key, data) caches[key] = { data = data, t = os.time() } end

local function cache_refresh(key, fetch)
  local c = caches[key]
  if not c then c = {} caches[key] = c end
  c.pending = true
  c.waiting = c.waiting or {}
  fetch(function(data)
    local entry = caches[key]
    if not entry then return end
    entry.data = data
    entry.t = os.time()
    entry.pending = false
    local waiting = entry.waiting or {}
    entry.waiting = {}
    for _, w in ipairs(waiting) do
      vim.schedule(function() w(data) end)
    end
  end)
end

local function cache_get(key, ttl, fetch, cb)
  local c = caches[key]
  if c and c.data and (os.time() - c.t) < ttl then
    return cb(c.data)
  end
  if c and c.pending then
    c.waiting[#c.waiting + 1] = cb
    return
  end
  if c and c.data then
    cache_refresh(key, fetch) -- stale: answer now, refresh in the background
    return cb(c.data)
  end
  caches[key] = { pending = true, waiting = { cb } }
  cache_refresh(key, fetch)
end

-- Fetchers for '@' -------------------------------------------------------------

local function fetch_zoxide(cb)
  if vim.fn.executable('zoxide') == 0 then cb({}) return end
  vim.system({ 'zoxide', 'query', '-ls' }, { text = true }, function(res)
    vim.schedule(function()
      local out = {}
      if res.code == 0 and res.stdout then
        for l in res.stdout:gmatch('[^\n]+') do
          local score, path = l:match('^%s*([%d.]+)%s+(.+)$')
          if score and path then
            path = strip_slashes(path)
            if path ~= '' and path ~= '/' and path ~= HOME and not M._is_temp_dir(path)
              and not ZOX_DENYLIST[contract_home(path)]
              and vim.uv.fs_stat(path) then
              out[#out + 1] = { score = tonumber(score) or 0, path = path }
            end
          end
        end
      end
      cb(out)
    end)
  end)
end

local function fetch_files(cwd, cb)
  if vim.fn.executable('fd') == 0 then cb({}) return end
  vim.system({
    'fd', '--hidden', '--exclude', '.git', '--type', 'f', '--type', 'd',
    '--max-results', '5000', '.',
  }, { cwd = cwd, text = true }, function(res)
    vim.schedule(function()
      local out = {}
      if res.code == 0 and res.stdout then
        for line in res.stdout:gmatch('[^\n]+') do
          -- fd 10.x prints directories with a trailing '/' — that's the
          -- only dir marker in the output, so keep the flag and strip it
          out[#out + 1] = {
            path = line:gsub('/+$', ''),
            dir = line:sub(-1) == '/',
          }
        end
      end
      cb(out)
    end)
  end)
end

-- LSP server ------------------------------------------------------------------

local function to_lsp_items(entries, tok, line, cursor_col)
  local token = tok.trigger .. tok.query
  local out = {}
  for rank, e in ipairs(entries) do
    out[#out + 1] = {
      label = e.label,
      detail = e.detail,
      filterText = token,
      sortText = ('%04d'):format(rank),
      textEdit = {
        range = {
          start = { line = line, character = tok.col },
          ['end'] = { line = line, character = cursor_col },
        },
        newText = e.text,
      },
    }
  end
  return out
end

local EMPTY_RESULT = { isIncomplete = false, items = {} }

local function handle_completion(params, reply)
  local pos = params and params.position
  local uri = params and params.textDocument and params.textDocument.uri
  if not (pos and type(pos.character) == 'number' and type(pos.line) == 'number' and uri) then
    return reply(EMPTY_RESULT)
  end
  local bufnr = vim.uri_to_bufnr(uri)
  if not vim.api.nvim_buf_is_valid(bufnr) then return reply(EMPTY_RESULT) end
  local line = (vim.api.nvim_buf_get_lines(bufnr, pos.line, pos.line + 1, false) or {})[1] or ''
  -- positionEncoding = utf-8: pos.character is a byte column
  local tok = M._parse_token(line:sub(1, pos.character))
  if not tok then return reply(EMPTY_RESULT) end
  local cwd = vim.fn.getcwd()
  local function respond(data)
    -- pcall: when the cache was cold this runs later from a callback — an
    -- error here must still answer the LSP request, or mini.completion waits
    -- forever
    local ok = pcall(function()
      local entries = M._complete({
        trigger = tok.trigger, query = tok.query, cwd = cwd, data = data,
      })
      reply({
        isIncomplete = true,
        items = to_lsp_items(entries, tok, pos.line, pos.character),
      })
    end)
    if not ok then reply(EMPTY_RESULT) end
  end
  if tok.trigger == '@' then
    cache_get(KEY_ZOXIDE, TTL.zoxide, fetch_zoxide, function(z)
      local data = { zoxide = z }
      if M._is_temp_dir(cwd) then return respond(data) end
      cache_get(key_files(cwd), TTL.files, function(cb2) fetch_files(cwd, cb2) end, function(f)
        data.files = f
        respond(data)
      end)
    end)
  elseif tok.trigger == '#' then
    cache_get(KEY_MRS, TTL.mrs, fetch_mrs, function(m) respond({ mrs = m }) end)
  elseif tok.trigger == '$' then
    cache_get(KEY_TASKS, TTL.tasks, fetch_tasks, function(t) respond({ tasks = t }) end)
  elseif tok.trigger == '%' then
    cache_get(key_skills(cwd), TTL.skills, function(cb2) fetch_skills(cwd, cb2) end, function(s)
      respond({ skills = s })
    end)
  else
    reply(EMPTY_RESULT)
  end
end

--- In-process LSP server (works with mini.completion; see module comment).
local function make_server(dispatchers)
  local next_id = 0
  local closing = false
  return {
    request = function(method, params, callback)
      next_id = next_id + 1
      local id = next_id
      if method == 'initialize' then
        callback(nil, {
          capabilities = {
            positionEncoding = 'utf-8',
            completionProvider = { triggerCharacters = TRIGGERS },
          },
        })
      elseif method == 'textDocument/completion' then
        local replied = false
        local ok, err = pcall(handle_completion, params, function(result)
          if replied then return end
          replied = true
          callback(nil, result)
        end)
        if not ok then
          vim.schedule(function()
            if not replied then
              replied = true
              callback(err, nil)
            end
          end)
        end
      elseif method == 'shutdown' then
        callback(nil, nil)
      end
      return true, id
    end,
    notify = function(method)
      if method == 'exit' then dispatchers.on_exit(0, 15) end
      return true
    end,
    is_closing = function() return closing end,
    terminate = function() closing = true end,
  }
end

-- Attach + setup --------------------------------------------------------------

local attached = {}
local BUF_AUGROUP = 'prompt_complete_buf'

--- After accepting a `@…/` directory item from this server, re-run
--- completion so its entries are offered (typed trigger characters don't
--- fire for inserted text, so `/` alone can't re-trigger).
function M._on_complete_done(buf, item)
  local lsp_item = item and item.user_data and item.user_data.lsp and item.user_data.lsp.item
  if type(lsp_item) ~= 'table' then return end
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf, name = 'prompt_complete' })) do
    if lsp_item.client_id == c.id then
      local text = (lsp_item.textEdit and lsp_item.textEdit.newText) or item.word or ''
      if text:sub(-1) == '/' then
        vim.schedule(function()
          if _G.MiniCompletion then MiniCompletion.complete_twostage(false, true) end
        end)
      end
      return
    end
  end
end

local function attach(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  if not vim.api.nvim_buf_is_valid(buf) or attached[buf] then return end
  attached[buf] = true
  vim.lsp.start({
    name = 'prompt_complete',
    cmd = make_server,
  }, {
    bufnr = buf,
    reuse_client = function(client, config) return client.name == config.name end,
  })
  -- 'fuzzy' in 'completeopt' makes mini.completion re-sort by matchfuzzy and
  -- ignore sortText.  Drop it for this buffer only — 'completeopt' is
  -- buffer-local, and mini reads vim.o (the current buffer's value) at
  -- request-processing time.
  -- An empty local value means "use the global", so start from the global
  -- then; and never set '' (that would unset the local value again).
  local cur = vim.bo[buf].completeopt
  if cur == '' then cur = vim.go.completeopt end
  local flags = vim.tbl_filter(function(f) return f ~= 'fuzzy' end,
    vim.split(cur, ',', { trimempty = true }))
  local value = table.concat(flags, ',')
  if value == '' then value = 'menuone' end
  vim.api.nvim_set_option_value('completeopt', value, { buf = buf })
  -- buffer-local autocmds in a group, cleared per buffer first: re-attaching
  -- after :e! (BufUnload -> BufReadPost) or a second :PromptComplete must not
  -- stack them (the CompleteDone re-trigger would fire once per copy)
  local group = vim.api.nvim_create_augroup(BUF_AUGROUP, { clear = false })
  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  vim.api.nvim_create_autocmd('CompleteDone', {
    group = group,
    buffer = buf,
    callback = function(ev) M._on_complete_done(ev.buf, vim.v.completed_item) end,
    desc = 'prompt_complete: re-trigger completion after inserting a directory path',
  })
  vim.api.nvim_create_autocmd('BufUnload', {
    group = group,
    buffer = buf,
    callback = function(ev) attached[ev.buf] = nil end,
    desc = 'prompt_complete: detach bookkeeping',
  })
end

local function is_prompt_buffer(name)
  if type(name) ~= 'string' or name == '' then return false end
  local variants = { name, vim.fs.normalize(vim.fn.resolve(name)) }
  for _, v in ipairs(variants) do
    for _, pat in ipairs(BUF_PATTERNS) do
      if v:find(pat) then return true end
    end
  end
  return false
end

function M.setup()
  local group = vim.api.nvim_create_augroup('prompt_complete', { clear = true })
  vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufNewFile', 'FileType' }, {
    group = group,
    callback = function(ev)
      if attached[ev.buf] then return end
      if is_prompt_buffer(vim.api.nvim_buf_get_name(ev.buf)) then attach(ev.buf) end
    end,
    desc = 'prompt_complete: attach to pi Ctrl+g / kickoff prompt buffers',
  })
  vim.api.nvim_create_user_command('PromptComplete', function() attach(0) end, {
    desc = 'Attach the prompt_complete server to the current buffer',
  })
end

-- Exposed for tests -----------------------------------------------------------

M._read_frontmatter = read_frontmatter
M._list_dir = default_list_dir
M._fetch_files = fetch_files
M._key_zoxide = KEY_ZOXIDE
M._key_mrs = KEY_MRS
M._key_tasks = KEY_TASKS
M._key_files = key_files
M._key_skills = key_skills

return M
