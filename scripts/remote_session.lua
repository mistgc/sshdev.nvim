-- sshdev.nvim remote server helper: session persistence.
--
-- Copied to the remote host as
--   ~/.sshdev.nvim/workspace-profiles/--<host>--<ws-path>--/session.lua
-- and loaded by the remote server with
--   nvim --headless --listen 127.0.0.1:<port> -c 'luafile <ws profile>/session.lua'
--
-- Environment set by the start script:
--   SSHDEV_REMOTE=1
--   SSHDEV_WORKSPACE_PROFILE=<absolute workspace profile dir>
--   SSHDEV_NVIM_PROFILE=<absolute nvim profile dir>
--   SSHDEV_WORKSPACE=<absolute remote project directory>
--   SSHDEV_SESSION=<absolute session.vim path, or empty>
--   SSHDEV_RESTORE=1|0
--
-- Responsibilities (deliberately minimal -- there is NO quit hijacking):
--   1. restore session.vim when the server (re)starts, if configured
--   2. save session.vim when the server exits, so the next :SshDevConnect
--      brings the user back to the same buffers/windows/layout
--   3. keep the server rooted in the workspace: a terminal buffer or a
--      window-local directory recorded in session.vim can leave the
--      CURRENT window (and libuv's cwd) somewhere else, typically $HOME;
--      file-tree plugins such as nvim-tree would then open at the wrong
--      root even though vim.fn.getcwd(-1, -1) reports the workspace
--   4. re-establish FileType on the restored buffers: session sourcing
--      reads them with the ordinary read events suppressed (no
--      BufReadPost/FileType), so treesitter/LSP/syntax never attach
--      without this step
--
-- Self-contained: it must not require any plugin (the uploaded config may
-- not include sshdev.nvim).

if vim.env.SSHDEV_REMOTE ~= '1' then
  return
end

local session_path = vim.env.SSHDEV_SESSION or ''
local restore = vim.env.SSHDEV_RESTORE ~= '0'
-- SSHDEV_PROFILE is the pre-refactor name; keep reading it for one upgrade.
local workspace_profile = vim.env.SSHDEV_WORKSPACE_PROFILE or vim.env.SSHDEV_PROFILE or ''
local nvim_profile = vim.env.SSHDEV_NVIM_PROFILE or ''
local workspace = vim.env.SSHDEV_WORKSPACE or ''

local function esc(p)
  return vim.fn.fnameescape(p)
end

local restored = false

---The workspace directory to keep the server rooted in.
---
---SSHDEV_WORKSPACE is exported by the server start script. Older servers
---started before that variable existed fall back to the workspace.txt
---metadata next to session.lua.
---@return string
local function workspace_dir()
  if workspace ~= '' then
    return workspace
  end
  if workspace_profile ~= '' then
    local f = io.open(workspace_profile .. '/workspace.txt', 'r')
    if f then
      local line = f:read('*l')
      f:close()
      if type(line) == 'string' then
        return vim.trim(line)
      end
    end
  end
  return ''
end

---Restore the global/current-window working directory to the workspace.
---
---Sourcing session.vim restores buffers and windows, but a restored
---terminal (or a stale window-local directory) can make the current window
---and vim.uv.cwd() point somewhere else -- usually $HOME. nvim-tree roots
---itself with vim.uv.cwd(), so it would open at $HOME instead of the
---project. Normalize every window in every tab, not just the current one.
local function restore_workspace_cwd()
  local dir = workspace_dir()
  local stat = dir ~= '' and vim.uv.fs_stat(dir) or nil
  if not stat or stat.type ~= 'directory' then
    return
  end
  -- nvim_set_current_dir() is the global-cwd API; running it in a window's
  -- context also clears that window's local directory, like :cd does.
  pcall(vim.api.nvim_set_current_dir, dir)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_call, win, function()
        vim.api.nvim_set_current_dir(dir)
      end)
    end
  end
end

---Re-establish FileType on the buffers the session restored.
---
---Session sourcing loads the buffers' content but skips the read events
---(no BufReadPost -> no filetype detection, no FileType), so the restored
---buffers end up with content but filetype "" and treesitter/LSP/syntax
---never attach -- until this repairs it:
---   * buffers without a filetype get one through explicit detection
---     (vim.filetype.match); assigning 'filetype' fires FileType
---   * buffers that already have one get FileType re-fired, for handlers
---     that were registered only later (lazy.nvim and friends defer
---     plugin loading until the first UI attaches)
local function reestablish_filetypes()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.fn.buflisted(b) == 1 then
      if vim.bo[b].filetype == '' then
        local ft = vim.filetype.match({ buf = b })
        if type(ft) == 'string' and ft ~= '' then
          pcall(function()
            vim.bo[b].filetype = ft -- assigning fires FileType
          end)
        end
      else
        -- re-fire FileType in the buffer's own context; handlers that
        -- registered after the restore (lazy loading at UIEnter) attach now
        pcall(function()
          vim.api.nvim_buf_call(b, function()
            vim.cmd('doautocmd FileType')
          end)
        end)
      end
    end
  end
end

---Restore the saved session once the user config finished loading.
local function restore_session()
  if restored or not restore or session_path == '' then
    return
  end
  restored = true
  if vim.fn.filereadable(session_path) == 1 then
    local ok = pcall(vim.cmd, 'silent! source ' .. esc(session_path))
    restore_workspace_cwd()
    if ok then
      -- handlers registered at init time attach right away; plugin
      -- managers that defer loading until UIEnter get a second pass
      reestablish_filetypes()
      vim.api.nvim_create_autocmd('UIEnter', {
        once = true,
        callback = function()
          -- lazy loading settles around UIEnter; give it a moment so the
          -- second pass sees the late-registered FileType handlers
          restore_workspace_cwd()
          vim.defer_fn(function()
            restore_workspace_cwd()
            reestablish_filetypes()
          end, 300)
        end,
        desc = 'sshdev: re-attach treesitter/LSP to the restored buffers',
      })
      pcall(vim.api.nvim_echo, {
        { ('sshdev: session restored from %s'):format(session_path), 'None' },
      }, false, {})
    else
      pcall(vim.notify, 'sshdev: could not restore ' .. session_path, vim.log.levels.WARN)
    end
  end
end

vim.api.nvim_create_autocmd('VimEnter', {
  callback = restore_session,
  desc = 'sshdev: restore the saved remote session',
})

---Persist the session so the next connection starts where this one ended.
local function save_session()
  if session_path == '' then
    return
  end
  local dir = vim.fs.dirname(session_path)
  if dir and vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, 'p')
  end
  -- mksession! writes the file even if it already exists
  pcall(vim.cmd, 'silent! mksession! ' .. esc(session_path))
end

-- VimLeavePre covers :q, :wq, :cquit (partially) and SIGTERM (our stop
-- script). SIGKILL cannot be handled; nothing survives that.
vim.api.nvim_create_autocmd('VimLeavePre', {
  callback = save_session,
  desc = 'sshdev: save the session for the next connection',
})

-- Snapshot on focus loss too, so a crash or reboot loses little.
vim.api.nvim_create_autocmd({ 'FocusLost', 'VimSuspend' }, {
  callback = function()
    vim.schedule(save_session)
  end,
  desc = 'sshdev: snapshot the session',
})

if workspace_profile ~= '' then
  local label = ('sshdev: workspace profile %s'):format(workspace_profile)
  if nvim_profile ~= '' then
    label = label .. (' (nvim profile %s)'):format(nvim_profile)
  end
  pcall(vim.api.nvim_echo, { { label, 'None' } }, false, {})
end
