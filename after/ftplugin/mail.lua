-- Mail-buffer grammar check via local MLX (`omlx` adapter, 127.0.0.1:8000).
--
-- Keymaps (buffer-local, mail filetype only):
--   ,mg (normal)  — check current paragraph
--   ,mg (visual)  — check selection
--   ,mQ (normal)  — open quickfix with grammar issues from last check
--   ,mG (normal)  — clear grammar diagnostics + floater + quickfix
--
-- Async, non-blocking. Results delivered in two forms:
--   1. vim.diagnostic entries (jumpable via ]d / [d, hover, virtual text)
--   2. floating window with prose summary + optional rewrite
--
-- The model is prompted to return JSON. Robust to markdown fence wrapping and
-- non-compliant responses (falls back to prose-only in the floater).

local API_URL = 'http://127.0.0.1:8000/v1/chat/completions'
local MODEL = 'mlx-community--gemma-4-12B-it-4bit'
local API_KEY = 'omlx-tutf5wbgbc9caelk'
local DIAG_NS = vim.api.nvim_create_namespace 'mail-grammar'

local SYSTEM_PROMPT = [[
You are an email grammar and clarity reviewer. The user will send an email
paragraph or selection. Each line is prefixed with L<n>: showing its 1-indexed
line number within the paragraph (NOT the buffer). Ignore that prefix when
judging the prose.

Return a JSON object with two keys:

{
  "issues": [
    {
      "line": <1-indexed line number within the input paragraph>,
      "severity": "error" | "warn" | "info",
      "message": "<one-line description of the problem>",
      "suggestion": "<one-line fix, or empty string if none>"
    }
  ],
  "summary": "<one to three short sentences of overall feedback, plain markdown>"
}

Rules:
- Focus on grammar, tense, subject-verb agreement, article usage (a/an/the),
  prepositions, and unclear phrasing. Ignore signatures, mail headers
  (From/To/Cc/Subject/Date), and quoted lines starting with '>'.
- Use "error" for clear grammar mistakes, "warn" for style/clarity issues,
  "info" for suggestions.
- If the input is clean, return {"issues": [], "summary": "Looks good."}.
- Respond in the same language as the input.
- Output ONLY the JSON object, no markdown fence, no commentary.
]]

local M = {}

-- ---------- selection helpers ----------

-- Returns text (string) plus buf_start_line (1-indexed line in current buffer).
local function get_current_paragraph()
  local total = vim.api.nvim_buf_line_count(0)
  local cur = vim.api.nvim_win_get_cursor(0)[1]
  local s = cur
  while s > 1 and vim.api.nvim_buf_get_lines(0, s - 2, s - 1, false)[1] ~= '' do
    s = s - 1
  end
  local e = cur
  while e < total and vim.api.nvim_buf_get_lines(0, e, e + 1, false)[1] ~= '' do
    e = e + 1
  end
  local lines = vim.api.nvim_buf_get_lines(0, s - 1, e, false)
  return table.concat(lines, '\n'), s
end

-- Called from visual mode after '<Esc>'. Returns text + first line of selection.
local function get_visual_selection()
  local s_start = vim.fn.getpos "'<"
  local s_end = vim.fn.getpos "'>"
  local lines = vim.api.nvim_buf_get_lines(0, s_start[2] - 1, s_end[2], false)
  if #lines == 0 then return '', s_start[2] end
  -- For simplicity we always treat visual selection as whole-line ranges.
  return table.concat(lines, '\n'), s_start[2]
end

-- ---------- prompt prep ----------

local function tag_lines_with_ln(text)
  local out = {}
  for i, line in ipairs(vim.split(text, '\n', { plain = true })) do
    out[i] = string.format('L%d: %s', i, line)
  end
  return table.concat(out, '\n')
end

-- ---------- floating window ----------

local last_float_win = nil

local function open_result_window(placeholder)
  -- Reuse the existing float if it's still valid, otherwise create a new one.
  local buf
  if last_float_win and vim.api.nvim_win_is_valid(last_float_win) then
    buf = vim.api.nvim_win_get_buf(last_float_win)
  else
    buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = 'nofile'
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].filetype = 'markdown'

    local width = math.min(80, math.floor(vim.o.columns * 0.4))
    local height = math.min(30, math.floor(vim.o.lines * 0.6))
    last_float_win = vim.api.nvim_open_win(buf, false, {
      relative = 'editor',
      anchor = 'NE',
      row = 1,
      col = vim.o.columns - 1,
      width = width,
      height = height,
      style = 'minimal',
      border = 'rounded',
      title = ' Grammar check (,mg) ',
      title_pos = 'center',
      focusable = true,
    })
    vim.wo[last_float_win].wrap = true
    vim.wo[last_float_win].linebreak = true
    vim.wo[last_float_win].conceallevel = 2

    local win = last_float_win
    vim.keymap.set('n', 'q', function()
      if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
    end, { buffer = buf, nowait = true })
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(placeholder, '\n'))
  vim.bo[buf].modifiable = false
  return buf
end

local function update_float(buf, text)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text or '', '\n'))
  vim.bo[buf].modifiable = false
end

-- ---------- response parsing ----------

-- Try to pull a JSON object out of raw model output, tolerating markdown fences.
local function extract_json(str)
  if not str then return nil end
  -- Strip ```json ... ``` or ``` ... ``` fences if present.
  local fenced = str:match '```json%s*(.-)```' or str:match '```%s*(.-)```'
  if fenced then str = fenced end
  -- Grab the outermost {...} object.
  local first = str:find '{'
  local last = str:reverse():find '}'
  if not first or not last then return nil end
  last = #str - last + 1
  local candidate = str:sub(first, last)
  local ok, decoded = pcall(vim.json.decode, candidate)
  if ok then return decoded end
  return nil
end

local SEV = {
  error = vim.diagnostic.severity.ERROR,
  warn = vim.diagnostic.severity.WARN,
  warning = vim.diagnostic.severity.WARN,
  info = vim.diagnostic.severity.INFO,
  hint = vim.diagnostic.severity.HINT,
}

-- Convert issues array + paragraph-start line into vim.diagnostic entries.
local function issues_to_diagnostics(issues, buf_start_line, paragraph_text)
  local diagnostics = {}
  local paragraph_lines = vim.split(paragraph_text, '\n', { plain = true })
  for _, issue in ipairs(issues or {}) do
    local rel_line = tonumber(issue.line) or 1
    local buf_line = buf_start_line + rel_line - 2 -- 0-indexed for diagnostic API
    if buf_line < 0 then buf_line = 0 end
    local line_text = paragraph_lines[rel_line] or ''
    local msg = issue.message or ''
    if issue.suggestion and issue.suggestion ~= '' then
      msg = msg .. '  → ' .. issue.suggestion
    end
    diagnostics[#diagnostics + 1] = {
      lnum = buf_line,
      col = 0,
      end_col = #line_text,
      severity = SEV[(issue.severity or 'warn'):lower()] or vim.diagnostic.severity.WARN,
      source = 'mail-grammar',
      message = msg,
    }
  end
  return diagnostics
end

-- ---------- main entry ----------

function M.check(text, buf_start_line)
  text = (text or ''):gsub('^%s+', ''):gsub('%s+$', '')
  if text == '' then
    vim.notify('Grammar check: nothing to check', vim.log.levels.WARN)
    return
  end

  local buf = vim.api.nvim_get_current_buf()
  local float_buf = open_result_window '⏳ Analyzing…\n\n(model: gemma-4-12B-it-4bit @ omlx)\n(press q to close)'

  -- Clear previous diagnostics from our namespace before running a new check.
  vim.diagnostic.reset(DIAG_NS, buf)

  local tagged = tag_lines_with_ln(text)
  local body = vim.json.encode {
    model = MODEL,
    messages = {
      { role = 'system', content = SYSTEM_PROMPT },
      { role = 'user', content = tagged },
    },
    temperature = 0.2,
    stream = false,
  }

  vim.system({
    'curl', '-sS', '--max-time', '60',
    '-H', 'Content-Type: application/json',
    '-H', 'Authorization: Bearer ' .. API_KEY,
    '-d', body,
    API_URL,
  }, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        update_float(float_buf, ('❌ curl failed (exit %d)\n\n%s\n\nIs omlx running at %s?')
          :format(res.code, res.stderr or '(no stderr)', API_URL))
        return
      end

      -- Extract chat completion content.
      local ok, decoded = pcall(vim.json.decode, res.stdout or '')
      if not ok or not decoded or not decoded.choices or not decoded.choices[1] then
        update_float(float_buf, '❌ Invalid response from omlx.\n\nraw:\n' .. (res.stdout or ''))
        return
      end
      local content = decoded.choices[1].message and decoded.choices[1].message.content or ''

      -- Try structured path.
      local parsed = extract_json(content)
      if parsed and type(parsed) == 'table' and parsed.issues then
        local diagnostics = issues_to_diagnostics(parsed.issues, buf_start_line, text)
        if vim.api.nvim_buf_is_valid(buf) then
          vim.diagnostic.set(DIAG_NS, buf, diagnostics)
          -- Mirror into quickfix so :copen / ]q [q / telescope quickfix work.
          local qf = {}
          for _, d in ipairs(diagnostics) do
            qf[#qf + 1] = {
              bufnr = buf,
              lnum = d.lnum + 1,
              col = (d.col or 0) + 1,
              text = d.message,
              type = d.severity == vim.diagnostic.severity.ERROR and 'E'
                  or d.severity == vim.diagnostic.severity.WARN and 'W'
                  or 'I',
            }
          end
          vim.fn.setqflist({}, ' ', { title = 'Mail grammar', items = qf })
        end
        local summary = parsed.summary or ''
        local n = #diagnostics
        local header = ('# Grammar check\n\n**%d issue%s**  ·  `]d` next  ·  `[d` prev  ·  `,mQ` quickfix  ·  `,mG` clear\n\n')
          :format(n, n == 1 and '' or 's')
        update_float(float_buf, header .. summary)
        if n == 0 then
          vim.notify('Grammar: looks clean', vim.log.levels.INFO)
        else
          vim.notify(('Grammar: %d issue%s'):format(n, n == 1 and '' or 's'), vim.log.levels.WARN)
        end
        return
      end

      -- Fallback: show raw model prose in the floater.
      update_float(float_buf,
        '# Grammar check (unstructured response)\n\n'
        .. '(Model did not return parsable JSON; showing prose feedback.)\n\n'
        .. content)
    end)
  end)
end

function M.clear()
  vim.diagnostic.reset(DIAG_NS, 0)
  if last_float_win and vim.api.nvim_win_is_valid(last_float_win) then
    vim.api.nvim_win_close(last_float_win, true)
  end
  last_float_win = nil
  -- Only clear qf if it's ours — don't clobber unrelated qf state.
  if vim.fn.getqflist({ title = 0 }).title == 'Mail grammar' then
    vim.fn.setqflist({}, ' ', { title = 'Mail grammar', items = {} })
    vim.cmd 'cclose'
  end
end

function M.open_qf()
  if vim.fn.getqflist({ title = 0 }).title ~= 'Mail grammar' then
    vim.notify('No grammar quickfix from last check. Run ,mg first.', vim.log.levels.WARN)
    return
  end
  vim.cmd 'copen'
end

-- ---------- keymaps ----------

vim.keymap.set('n', ',mg', function()
  local text, start_line = get_current_paragraph()
  M.check(text, start_line)
end, {
  buffer = true, desc = ' Grammar check paragraph (async local LLM)',
})

vim.keymap.set('v', ',mg', function()
  -- Leave visual mode so `'< '>` marks resolve.
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', false)
  local text, start_line = get_visual_selection()
  M.check(text, start_line)
end, {
  buffer = true, desc = ' Grammar check selection (async local LLM)',
})

vim.keymap.set('n', ',mG', M.clear, {
  buffer = true, desc = ' Clear grammar diagnostics',
})

vim.keymap.set('n', ',mQ', M.open_qf, {
  buffer = true, desc = ' Open grammar quickfix',
})

return M
