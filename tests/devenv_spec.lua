--- DevEnv unit/integration tests (no real SSH needed).
---
--- The remote boundary is represented by rendered POSIX sh templates plus a
--- mocked `Ssh.run_script_clean`; the runtime chunk is executed in THIS nvim.

local Util = require('sshdev.util')
local Config = require('sshdev.config')
local Ssh = require('sshdev.ssh')
local Scripts = require('sshdev.remote_scripts')
local Store = require('sshdev.devenv.store')
local Snapshot = require('sshdev.devenv.snapshot')
local DevEnv = require('sshdev.devenv')
local Python = require('sshdev.devenv.python')
local Node = require('sshdev.devenv.node')
local Detect = require('sshdev.devenv.node.detect')

local T = require('tests.harness')
local eq, ok, not_ok = T.eq, T.ok, T.not_ok

local uv = vim.uv or vim.loop

local function write_file(path, text)
  Util.mkdir_p(vim.fs.dirname(path))
  local fd = assert(uv.fs_open(path, 'w', 420), 'cannot write ' .. tostring(path))
  uv.fs_write(fd, text, 0)
  uv.fs_close(fd)
end

local function read_file(path)
  local fd = uv.fs_open(path, 'r', 438)
  if not fd then
    return nil
  end
  local st = uv.fs_fstat(fd)
  local data = st and st.size > 0 and uv.fs_read(fd, st.size, 0) or ''
  uv.fs_close(fd)
  return data
end

local tok = 0
local function token_from(script)
  local token = script:match("TOKEN='([^']+)'")
  if token then
    return token
  end
  tok = tok + 1
  return 'testtoken' .. tok
end

---Mock the clean remote runner. `spec` fields are raw file contents / markers.
---@param spec table
---@return function restore
local function mock_remote(spec)
  local orig_clean = Ssh.run_script_clean
  local orig_upload = Ssh.upload_file
  Ssh.run_script_clean = function(_, _, script)
    if script:find('DEVENV_FILE=', 1, true) then
      if spec.devenv == nil then
        return { code = 0, stdout = 'SSHDEV:FILE=no\n', stderr = '' }
      end
      local token = token_from(script)
      return {
        code = 0,
        stdout = ('SSHDEV:FILE=yes\nSSHDEV:BEGIN-%s\n%s\nSSHDEV:END-%s\n'):format(
          token,
          spec.devenv,
          token
        ),
        stderr = '',
      }
    end
    if script:find('DEVENV_DIR=ok', 1, true) then
      return { code = 0, stdout = 'SSHDEV:DEVENV_DIR=ok\n', stderr = '' }
    end
    if script:find('SSHDEV:DEVENV=ok', 1, true) then
      spec.stored = true
      return { code = 0, stdout = 'SSHDEV:DEVENV=ok\n', stderr = '' }
    end
    if script:find('SSHDEV:DECL', 1, true) then
      local decl = spec.declaration
      if decl == nil then
        return { code = 0, stdout = 'SSHDEV:DECL=none\n', stderr = '' }
      end
      local token = token_from(script)
      return {
        code = 0,
        stdout = ('SSHDEV:DECL=.nvmrc\nSSHDEV:BEGIN-%s\n%s\nSSHDEV:END-%s\n'):format(
          token,
          decl,
          token
        ),
        stderr = '',
      }
    end
    if script:find('NODE_ROOT=', 1, true) then
      spec.last_node_script = script
      local version = script:match("VERSION='([^']+)'")
      if spec.node and version and version ~= '20.18.1' then
        return {
          code = 0,
          stdout = ('SSHDEV:ERROR=not-installed\nSSHDEV:VERSION=%s\n'):format(version),
          stderr = '',
        }
      end
      return spec.node or { code = 0, stdout = 'SSHDEV:ERROR=no-manager\n', stderr = '' }
    end
    if script:find("MODE='", 1, true) and script:find("VENV='", 1, true) then
      spec.last_python_script = script
      if script:find("MODE='explicit'", 1, true) then
        return spec.python_explicit
          or spec.python
          or { code = 0, stdout = 'SSHDEV:ERROR=no-venv\n', stderr = '' }
      end
      return spec.python or { code = 0, stdout = 'SSHDEV:PYTHON=absent\n', stderr = '' }
    end
    return { code = 0, stdout = '', stderr = '' }
  end
  Ssh.upload_file = function(_, _, _, _, _, _, _)
    if spec.upload_fail then
      return { code = 1, stdout = '', stderr = 'upload failed' }
    end
    return { code = 0, stdout = '', stderr = '' }
  end
  return function()
    Ssh.run_script_clean = orig_clean
    Ssh.upload_file = orig_upload
  end
end

local function fixture()
  local layout = {
    home = '/home/me',
    root = '/home/me/.sshdev.nvim',
    workspace = '/home/me/app',
    workspace_profile = '/home/me/.sshdev.nvim/workspace-profiles/--desk--home-me-app--',
    workspace_profile_key = '--desk--home-me-app--',
  }
  local parsed = Util.parse_dest('me@host:2222')
  parsed.workspace_profile = layout.workspace_profile
  parsed.workspace = layout.workspace
  local cfg = Config.build({})
  return cfg, parsed, layout
end

------------------------------------------------------------------ store

T.describe('devenv.store: missing file and {} are fully automatic', function()
  local missing = Store.parse(nil, false)
  eq(missing.corrupt, false)
  eq(missing.intents, {})
  local empty = Store.parse('{}', true)
  eq(empty.corrupt, false)
  eq(empty.intents, {})
  eq(empty.warnings, {})
end)

T.describe('devenv.store: off / path / version intent', function()
  local s = assert(
    Store.parse(
      '{"version":1,"python":{"mode":"path","path":".venv"},'
        .. '"node":{"mode":"version","version":"20.18.1"}}',
      true
    )
  )
  eq(s.corrupt, false)
  eq(s.intents.python, { mode = 'path', path = '.venv' })
  eq(s.intents.node, { mode = 'version', version = '20.18.1' })
  eq(Store.describe_intent(s.intents.python), '.venv')
  eq(Store.describe_intent({ mode = 'off' }), 'off')
  eq(Store.describe_intent(nil), 'auto')

  local off = assert(Store.parse('{"version":1,"python":{"mode":"off"}}', true))
  eq(off.intents.python, { mode = 'off' })
end)

T.describe('devenv.store: invalid JSON / schema / types warn and preserve', function()
  local bad = Store.parse('{not json', true)
  eq(bad.corrupt, true)
  ok(bad.reason:find('not valid JSON', 1, true) ~= nil)
  eq(bad.raw, nil)

  local version = Store.parse('{"version":2}', true)
  eq(version.corrupt, true)
  ok(version.reason:find('schema version 2', 1, true) ~= nil)

  local wrong = Store.parse('{"version":1,"python":[]}', true)
  eq(wrong.corrupt, false)
  ok(wrong.invalid.python:find('object', 1, true) ~= nil)
  ok(#wrong.warnings > 0, 'invalid entry warns')
  eq(wrong.intents.python, nil)

  local unknown = Store.parse('{"version":1,"future":true,"node":{"mode":"off","x":1}}', true)
  eq(unknown.corrupt, false)
  eq(unknown.raw.future, true, 'unknown top-level keys are preserved')
  ok(#unknown.warnings >= 2, 'unknown keys warn')
end)

T.describe('devenv.store: invalid explicit path/version never becomes auto', function()
  local s = Store.parse('{"version":1,"python":{"mode":"path","path":"../escape"}}', true)
  eq(s.intents.python, nil)
  ok(s.invalid.python:find('%.%.', 1, false) ~= nil or s.invalid.python:find('..', 1, true) ~= nil)

  local n = Store.parse('{"version":1,"node":{"mode":"version","version":"lts/*"}}', true)
  eq(n.intents.node, nil)
  ok(n.invalid.node:find('exact', 1, true) ~= nil)
end)

T.describe('devenv.store: auto removes only one language, unknown data survives', function()
  local raw = { version = 1, future = { keep = true }, python = { mode = 'off' } }
  local next_raw = Store.remove_language(raw, 'python')
  eq(next_raw.version, 1)
  eq(next_raw.python, nil)
  eq(next_raw.future, { keep = true })

  local set = Store.set_language(next_raw, 'node', { mode = 'version', version = '20.1.0' })
  eq(set.future, { keep = true })
  eq(set.node, { mode = 'version', version = '20.1.0' })
  eq(raw.python, { mode = 'off' }, 'the input is not mutated')
end)

------------------------------------------------------------------ parsing

T.describe('devenv.parse_command: status / auto / off / values', function()
  eq(DevEnv.parse_command(''), { action = 'status' })
  eq(DevEnv.parse_command('status'), { action = 'status' })
  eq(DevEnv.parse_command('auto'), { action = 'refresh' })
  eq(DevEnv.parse_command('python'), { action = 'status', language = 'python' })
  eq(DevEnv.parse_command('python status'), { action = 'status', language = 'python' })
  eq(DevEnv.parse_command('python auto'), { action = 'auto', language = 'python' })
  eq(DevEnv.parse_command('node off'), { action = 'off', language = 'node' })
  eq(DevEnv.parse_command('python .venv'), { action = 'set', language = 'python', value = '.venv' })
  eq(DevEnv.parse_command('node 20.18.1'), { action = 'set', language = 'node', value = '20.18.1' })
  eq(
    DevEnv.parse_command('python /srv/venvs/my project'),
    { action = 'set', language = 'python', value = '/srv/venvs/my project' },
    'spaces in the venv path survive'
  )
  eq(select(1, DevEnv.parse_command('python auto extra')), nil)
  eq(select(1, DevEnv.parse_command('ruby auto')), nil)
end)

T.describe('devenv.python: path validation', function()
  for _, bad in ipairs({ '', "a'b", 'a\tb', 'a\nb', '../x', 'a/../b' }) do
    eq(select(1, Python.parse_value(bad)), nil, ('rejects %q'):format(bad))
  end
  eq(Python.parse_value('.venv'), { mode = 'path', path = '.venv' })
  eq(Python.parse_value('tools/py venv'), { mode = 'path', path = 'tools/py venv' })
  eq(Python.parse_value('~/venvs/app'), { mode = 'path', path = '~/venvs/app' })
  eq(Python.parse_value('/srv/venv'), { mode = 'path', path = '/srv/venv' })
end)

T.describe('devenv.node: declaration parsing is exact and non-executing', function()
  eq(Detect.parse('20.18.1\n'), '20.18.1')
  eq(Detect.parse('v20.18.1'), '20.18.1')
  eq(Detect.parse('# comment\n\n20.18.1\n'), '20.18.1')
  eq(select(1, Detect.parse('lts/*')), nil)
  eq(select(1, Detect.parse('>=20')), nil)
  eq(select(1, Detect.parse('20.18.1\n20.19.0')), nil)
  eq(select(1, Detect.parse('20.18.1 --foo')), nil)
  eq(select(1, Detect.parse('')), nil)

  eq(Node.parse_value('20.18.1'), { mode = 'version', version = '20.18.1' })
  eq(Node.parse_value('v20.18.1'), { mode = 'version', version = '20.18.1' })
  eq(select(1, Node.parse_value('lts/*')), nil)
end)

-------------------------------------------------------------- composition

T.describe('devenv.snapshot: Node before Python; collisions are rejected', function()
  local parsed = Util.parse_dest('me@host')
  parsed.workspace_profile = '/p'
  local layout = { workspace = '/ws', workspace_profile = '/p', workspace_profile_key = 'k' }
  local s, err = Snapshot.compose({
    parsed = parsed,
    layout = layout,
    results = {
      python = {
        intent = '.venv',
        status = 'active',
        delta = {
          env = { VIRTUAL_ENV = '/ws/.venv' },
          unset = { PYTHONHOME = true },
          path_prepend = { '/ws/.venv/bin' },
        },
        info = { venv = '/ws/.venv', bin_dir = '/ws/.venv/bin', source = '.venv' },
      },
      node = {
        intent = '20.18.1',
        status = 'active',
        delta = { path_prepend = { '/home/me/.nvm/versions/node/v20.18.1/bin' } },
        info = { bin_dir = '/home/me/.nvm/versions/node/v20.18.1/bin', manager = 'nvm' },
      },
    },
  })
  ok(s ~= nil, tostring(err))
  eq(s.path_prepend, {
    '/home/me/.nvm/versions/node/v20.18.1/bin',
    '/ws/.venv/bin',
  }, 'Node is before Python deterministically')
  eq(s.env.VIRTUAL_ENV, '/ws/.venv')
  eq(s.unset.PYTHONHOME, true)
  ok(s.manifest_json:find('VIRTUAL_ENV', 1, true) ~= nil)
  not_ok(s.manifest_json:find('/ws/.venv', 1, true) == nil, 'manifest carries owned PATH entries')

  local same = Snapshot.compose({
    parsed = parsed,
    layout = layout,
    results = {
      python = { delta = { env = { SAME = 'v' } } },
      node = { delta = { env = { SAME = 'v' } } },
    },
  })
  ok(same ~= nil, 'identical env values are allowed')

  local differ, derr = Snapshot.compose({
    parsed = parsed,
    layout = layout,
    results = {
      python = { delta = { env = { SAME = 'a' } } },
      node = { delta = { env = { SAME = 'b' } } },
    },
  })
  eq(differ, nil)
  ok(derr:find('different values', 1, true) ~= nil)

  local setunset, serr = Snapshot.compose({
    parsed = parsed,
    layout = layout,
    results = {
      python = { delta = { env = { X = '1' } } },
      node = { delta = { unset = { X = true } } },
    },
  })
  eq(setunset, nil)
  ok(serr:find('set and unset', 1, true) ~= nil)
end)

T.describe('devenv.snapshot: shell fragment ordering, dedupe and export', function()
  if vim.fn.executable('sh') ~= 1 then
    print('  SKIP: no POSIX sh in PATH')
    return
  end
  local base = vim.fs.abspath('tests/.tmp/devenv-shell')
  Util.rmrf(base)
  Util.mkdir_p(base .. '/node/bin')
  Util.mkdir_p(base .. '/venv/bin')
  local node_bin = base .. '/node/bin'
  local venv_bin = base .. '/venv/bin'
  local snapshot = {
    env = { VIRTUAL_ENV = base .. '/venv' },
    unset = { PYTHONHOME = true, NODE_OPTIONS = true },
    path_prepend = { node_bin, venv_bin },
  }
  local fragment = Snapshot.render_shell(snapshot)
  ok(fragment:find("export VIRTUAL_ENV='" .. base .. "/venv'", 1, true) ~= nil)
  ok(fragment:find('unset PYTHONHOME', 1, true) ~= nil)
  ok(fragment:find('export PATH', 1, true) ~= nil)

  local script = fragment
    .. '\nprintf \'OUT=%s\\n\' "$PATH"\n'
    .. 'printf \'PY=%s\\n\' "${PYTHONHOME-unset}"\n'
    .. 'printf \'V=%s\\n\' "$VIRTUAL_ENV"\n'
  local f = base .. '/fragment.sh'
  write_file(f, script)
  local res = vim
    .system({ 'sh', f }, {
      env = { PATH = '/usr/bin:/bin:' .. venv_bin, PYTHONHOME = '/old' },
      text = true,
    })
    :wait()
  eq(res.code, 0, 'fragment runs: ' .. tostring(res.stderr))
  local out = res.stdout
  ok(
    out:find('OUT=' .. node_bin .. ':' .. venv_bin .. ':/usr/bin:/bin', 1, true) ~= nil,
    'DevEnv entries are first, the old duplicate is removed: ' .. out
  )
  ok(out:find('PY=unset', 1, true) ~= nil, 'PYTHONHOME is unset')
  ok(out:find('V=' .. base .. '/venv', 1, true) ~= nil)
  eq(select(2, out:gsub(vim.pesc(node_bin), '')), 1, 'the node entry appears once')
  eq(select(2, out:gsub(vim.pesc(venv_bin), '')), 1, 'the venv entry appears once')
  Util.rmrf(base)
end)

------------------------------------------------------------ runtime chunk

T.describe('devenv.runtime: owned PATH/env transition and manifest fallback', function()
  local saved = {
    PATH = vim.env.PATH,
    VIRTUAL_ENV = vim.env.VIRTUAL_ENV,
    PYTHONHOME = vim.env.PYTHONHOME,
    SSHDEV_DEVENV_MANIFEST = vim.env.SSHDEV_DEVENV_MANIFEST,
    applied = rawget(_G, 'SSHDEV_DEVENV_APPLIED'),
  }
  local okr, err = pcall(function()
    _G.SSHDEV_DEVENV_APPLIED = nil
    vim.env.PATH = '/usr/bin:/bin:/old/venv/bin'
    vim.env.VIRTUAL_ENV = nil
    vim.env.PYTHONHOME = '/old'
    -- an older server started with the snapshots exported by the start script
    vim.env.SSHDEV_DEVENV_MANIFEST = '{"env":["VIRTUAL_ENV"],"path":["/old/venv/bin"]}'

    local first = {
      workspace_profile = '/p',
      env = { VIRTUAL_ENV = '/old/venv' },
      unset = { PYTHONHOME = true },
      path_prepend = { '/old/venv/bin' },
    }
    DevEnv.apply_runtime(first)
    eq(
      vim.env.PATH,
      '/old/venv/bin:/usr/bin:/bin',
      'owned entry is removed from the base, then prepended'
    )
    eq(vim.env.VIRTUAL_ENV, '/old/venv')
    eq(vim.env.PYTHONHOME, nil)

    -- repeating the same push must not grow PATH
    DevEnv.apply_runtime(first)
    eq(vim.env.PATH, '/old/venv/bin:/usr/bin:/bin')

    -- switch to Node, then turn everything off
    local second = {
      workspace_profile = '/p',
      env = {},
      unset = {},
      path_prepend = { '/nvm/20/bin' },
    }
    DevEnv.apply_runtime(second)
    eq(vim.env.PATH, '/nvm/20/bin:/usr/bin:/bin', 'the old venv entry is gone')
    eq(vim.env.VIRTUAL_ENV, nil, 'the old owned variable is removed')

    DevEnv.apply_runtime({ workspace_profile = '/p', env = {}, unset = {}, path_prepend = {} })
    eq(vim.env.PATH, '/usr/bin:/bin', 'off removes only the owned entries')
    eq(vim.env.VIRTUAL_ENV, nil)

    -- no previous state and no new path must not wipe PATH
    _G.SSHDEV_DEVENV_APPLIED = nil
    vim.env.SSHDEV_DEVENV_MANIFEST = ''
    vim.env.PATH = '/keep/me'
    DevEnv.apply_runtime({ workspace_profile = '/fresh', env = {}, unset = {}, path_prepend = {} })
    eq(vim.env.PATH, '/keep/me', 'an empty snapshot leaves PATH untouched')
  end)
  vim.env.PATH = saved.PATH
  vim.env.VIRTUAL_ENV = saved.VIRTUAL_ENV
  vim.env.PYTHONHOME = saved.PYTHONHOME
  vim.env.SSHDEV_DEVENV_MANIFEST = saved.SSHDEV_DEVENV_MANIFEST
  _G.SSHDEV_DEVENV_APPLIED = saved.applied
  if not okr then
    error(err, 0)
  end
end)

---------------------------------------------------------- adapter probes

T.describe('devenv.python: auto / explicit resolution through the clean runner', function()
  local cfg, parsed, layout = fixture()
  local restore = mock_remote({
    python = {
      code = 0,
      stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\nSSHDEV:VERSION=Python 3.12.4\n',
    },
  })
  local okr, err = pcall(function()
    local ctx = {
      cfg = cfg,
      parsed = parsed,
      workspace = layout.workspace,
      home = layout.home,
      runner = require('sshdev.devenv.remote').runner(cfg, parsed),
    }
    local delta, perr, resolution = Python.resolve(ctx, nil)
    eq(perr, nil)
    eq(delta.env, { VIRTUAL_ENV = '/home/me/app/.venv' })
    eq(delta.unset, { PYTHONHOME = true })
    eq(delta.path_prepend, { '/home/me/app/.venv/bin' })
    eq(resolution.status, 'active')
    eq(resolution.source, '.venv')
    ok(resolution.version:find('Python 3.12', 1, true) ~= nil)
  end)
  restore()
  if not okr then
    error(err, 0)
  end
end)

T.describe('devenv.python: auto absence/broken vs explicit failure messages', function()
  local cfg, parsed, layout = fixture()
  local seen = {}
  local restore = mock_remote({
    python = { code = 0, stdout = 'SSHDEV:PYTHON=absent\n' },
    python_explicit = { code = 0, stdout = 'SSHDEV:ERROR=no-venv\n' },
  })
  local okr, err = pcall(function()
    local ctx = {
      cfg = cfg,
      parsed = parsed,
      workspace = layout.workspace,
      home = layout.home,
      runner = function(script)
        seen[#seen + 1] = script
        return Ssh.run_script_clean(cfg, parsed, script, {})
      end,
    }
    local delta, perr, resolution = Python.resolve(ctx, nil)
    eq(delta, nil)
    eq(perr, nil)
    eq(resolution.status, 'not_detected')

    local edelta, eerr = Python.resolve(ctx, { mode = 'path', path = '.venv' })
    eq(edelta, nil)
    ok(eerr:find('not usable', 1, true) ~= nil)
    ok(
      seen[#seen]:find("VENV='/home/me/app/.venv'", 1, true) ~= nil,
      'the explicit path is resolved against the remote workspace'
    )

    seen = {}
    Python.resolve(ctx, { mode = 'path', path = '~/venvs/app' })
    ok(
      seen[#seen]:find("VENV='/home/me/venvs/app'", 1, true) ~= nil,
      '~ is expanded against the remote HOME'
    )

    seen = {}
    Python.resolve(ctx, { mode = 'path', path = '/srv/my venv' })
    ok(
      seen[#seen]:find("VENV='/srv/my venv'", 1, true) ~= nil,
      'spaces survive in the remote script'
    )
  end)
  restore()
  if not okr then
    error(err, 0)
  end
end)

T.describe('devenv.node: declaration -> nvm resolution; auto misses are non-fatal', function()
  local cfg, parsed, layout = fixture()
  local restore = mock_remote({
    declaration = 'v20.18.1\n',
    node = {
      code = 0,
      stdout = 'SSHDEV:NODE=ok\nSSHDEV:MANAGER=nvm\nSSHDEV:VERSION=20.18.1\n'
        .. 'SSHDEV:BIN_DIR=/home/me/.nvm/versions/node/v20.18.1/bin\n'
        .. 'SSHDEV:NODE_BIN=/home/me/.nvm/versions/node/v20.18.1/bin/node\n'
        .. 'SSHDEV:NODE_VERSION=v20.18.1\n',
    },
  })
  local okr, err = pcall(function()
    local ctx = {
      cfg = cfg,
      parsed = parsed,
      workspace = layout.workspace,
      home = layout.home,
      runner = require('sshdev.devenv.remote').runner(cfg, parsed),
    }
    local delta, perr, resolution = Node.resolve(ctx, nil)
    eq(perr, nil)
    eq(delta.path_prepend, { '/home/me/.nvm/versions/node/v20.18.1/bin' })
    eq(resolution.status, 'active')
    eq(resolution.manager, 'nvm')
    eq(resolution.source, '.nvmrc')

    local edelta, eerr, eres = Node.resolve(ctx, { mode = 'version', version = '20.18.1' })
    eq(eerr, nil)
    eq(edelta.path_prepend, { '/home/me/.nvm/versions/node/v20.18.1/bin' })
    eq(eres.manager, 'nvm')

    local miss, merr, mres = Node.resolve(ctx, { mode = 'version', version = '99.0.0' })
    eq(miss, nil)
    ok(merr:find('not installed', 1, true) ~= nil, 'explicit missing version is an error')
    eq(mres, nil)
  end)
  restore()
  if not okr then
    error(err, 0)
  end
end)

T.describe('devenv.node: malformed declaration warns; missing nvm is a note', function()
  local cfg, parsed, layout = fixture()
  local restore = mock_remote({ declaration = 'lts/*\n' })
  local okr, err = pcall(function()
    local ctx = {
      cfg = cfg,
      parsed = parsed,
      workspace = layout.workspace,
      home = layout.home,
      runner = require('sshdev.devenv.remote').runner(cfg, parsed),
    }
    local delta, derr, resolution = Node.resolve(ctx, nil)
    eq(delta, nil)
    eq(derr, nil)
    eq(resolution.status, 'invalid')
    ok(resolution.warning:find('not a usable Node declaration', 1, true) ~= nil)
  end)
  restore()
  if not okr then
    error(err, 0)
  end

  restore = mock_remote({ declaration = '20.18.1\n' })
  local okr2, err2 = pcall(function()
    local ctx = {
      cfg = cfg,
      parsed = parsed,
      workspace = layout.workspace,
      home = layout.home,
      runner = require('sshdev.devenv.remote').runner(cfg, parsed),
    }
    local delta, derr, resolution = Node.resolve(ctx, nil)
    eq(delta, nil)
    eq(derr, nil)
    eq(resolution.status, 'not_detected')
    ok(resolution.note:find('nvm is not installed', 1, true) ~= nil)
  end)
  restore()
  if not okr2 then
    error(err2, 0)
  end
end)

-------------------------------------------------------- load / select

T.describe('devenv: load/resolve, strict explicit failure, select transaction', function()
  local cfg, parsed, layout = fixture()
  DevEnv.clear()
  local spec = {
    devenv = '{"version":1,"node":{"mode":"version","version":"20.18.1"}}',
    python = { code = 0, stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\n' },
    node = {
      code = 0,
      stdout = 'SSHDEV:NODE=ok\nSSHDEV:MANAGER=nvm\nSSHDEV:VERSION=20.18.1\n'
        .. 'SSHDEV:BIN_DIR=/home/me/.nvm/versions/node/v20.18.1/bin\n',
    },
  }
  local restore = mock_remote(spec)
  local okr, err = pcall(function()
    local snapshot, derr = DevEnv.prepare(cfg, parsed, layout)
    eq(derr, nil, tostring(derr))
    ok(snapshot ~= nil)
    eq(snapshot.env.VIRTUAL_ENV, '/home/me/app/.venv')
    eq(snapshot.path_prepend, {
      '/home/me/.nvm/versions/node/v20.18.1/bin',
      '/home/me/app/.venv/bin',
    })
    eq(DevEnv.active_for(parsed).workspace_profile, layout.workspace_profile)
    eq(DevEnv.active_for(parsed).environments.node.status, 'active')
    eq(DevEnv.active_for(parsed).environments.python.intent, 'auto')

    -- an explicit selection resolves first and persists only on success
    local select_snapshot, serr = DevEnv.select(
      { cfg = cfg, parsed = parsed, layout = layout, control = nil },
      { action = 'set', language = 'python', value = '.venv' }
    )
    eq(serr, nil, tostring(serr))
    eq(select_snapshot.environments.python.intent, '.venv')
    local on_disk = read_file(Store.local_path(layout.workspace_profile_key))
    ok(
      on_disk:find('"mode":"path"', 1, true) ~= nil
        or on_disk:find('"path":".venv"', 1, true) ~= nil
    )
    ok(on_disk:find('"node"', 1, true) ~= nil, 'the other language is preserved')

    -- auto removes only Python
    local cleared = DevEnv.select(
      { cfg = cfg, parsed = parsed, layout = layout, control = nil },
      { action = 'auto', language = 'python' }
    )
    ok(cleared ~= nil)
    on_disk = read_file(Store.local_path(layout.workspace_profile_key))
    not_ok(on_disk:find('"python"', 1, true) ~= nil, 'python intent was removed')
    ok(on_disk:find('"node"', 1, true) ~= nil)

    -- off persists and suppresses detection
    local off = DevEnv.select(
      { cfg = cfg, parsed = parsed, layout = layout, control = nil },
      { action = 'off', language = 'node' }
    )
    ok(off ~= nil)
    eq(off.environments.node.status, 'off')
    on_disk = read_file(Store.local_path(layout.workspace_profile_key))
    ok(on_disk:find('"mode":"off"', 1, true) ~= nil)
  end)
  restore()
  DevEnv.clear()
  if not okr then
    error(err, 0)
  end
end)

T.describe('devenv: failed explicit selection/upload changes nothing', function()
  local cfg, parsed, layout = fixture()
  DevEnv.clear()
  local spec = {
    devenv = '{"version":1,"python":{"mode":"path","path":".venv"}}',
    python = { code = 0, stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\n' },
  }
  local restore = mock_remote(spec)
  local okr, err = pcall(function()
    local snapshot = DevEnv.prepare(cfg, parsed, layout)
    ok(snapshot ~= nil)
    local before = read_file(Store.local_path(layout.workspace_profile_key))
    local path_before = vim.deepcopy(snapshot.path_prepend)

    -- explicit resolution failure
    spec.python = { code = 0, stdout = 'SSHDEV:ERROR=no-cfg\n' }
    local failed, ferr = DevEnv.select(
      { cfg = cfg, parsed = parsed, layout = layout, control = nil },
      { action = 'set', language = 'python', value = 'other' }
    )
    eq(failed, nil)
    ok(ferr:find('not usable', 1, true) ~= nil)
    eq(
      read_file(Store.local_path(layout.workspace_profile_key)),
      before,
      'devenv.json is unchanged after a failed resolution'
    )
    eq(DevEnv._state().snapshot.path_prepend, path_before, 'the active snapshot is unchanged')
    eq(DevEnv._state().store.intents.python, { mode = 'path', path = '.venv' })

    -- persistence failure (upload) after a successful resolution
    spec.python = { code = 0, stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\n' }
    spec.upload_fail = true
    local pfail, perr = DevEnv.select(
      { cfg = cfg, parsed = parsed, layout = layout, control = nil },
      { action = 'auto', language = 'python' }
    )
    eq(pfail, nil)
    ok(perr:find('uploading', 1, true) ~= nil)
    eq(spec.stored, nil, 'the remote atomic install was never reached')
    eq(DevEnv._state().snapshot.path_prepend, path_before, 'the active snapshot is unchanged')
  end)
  restore()
  DevEnv.clear()
  if not okr then
    error(err, 0)
  end
end)

T.describe('devenv: persist success + push failure is deferred, not rolled back', function()
  local cfg, parsed, layout = fixture()
  DevEnv.clear()
  local spec = {
    devenv = '{"version":1}',
    python = { code = 0, stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\n' },
  }
  local restore = mock_remote(spec)
  local orig_notify = vim.notify
  local notified = {}
  local okr, err = pcall(function()
    vim.notify = function(msg)
      notified[#notified + 1] = msg
    end
    local orig_rpc = vim.fn.rpcnotify
    vim.fn.rpcnotify = function()
      return 0
    end
    local okp, perm = pcall(function()
      local snapshot, serr = DevEnv.select(
        { cfg = cfg, parsed = parsed, layout = layout, control = { ch = 1 } },
        { action = 'set', language = 'python', value = '.venv' }
      )
      eq(serr, nil)
      ok(snapshot ~= nil)
      eq(snapshot.applied, false)
      ok(notified[#notified]:find('applies on the next', 1, true) ~= nil)
      local on_disk = read_file(Store.local_path(layout.workspace_profile_key))
      ok(on_disk:find('"python"', 1, true) ~= nil, 'the intent was persisted')
      eq(DevEnv._state().snapshot.applied, false, 'the active snapshot keeps the new selection')
    end)
    vim.fn.rpcnotify = orig_rpc
    if not okp then
      error(perm, 0)
    end
  end)
  vim.notify = orig_notify
  restore()
  DevEnv.clear()
  if not okr then
    error(err, 0)
  end
end)

T.describe('devenv: a late probe cannot replace a newer workspace snapshot', function()
  local cfg, parsed, layout = fixture()
  DevEnv.clear()
  local restore = mock_remote({
    devenv = '{"version":1,"python":{"mode":"path","path":".venv"}}',
    python = { code = 0, stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\n' },
  })
  local okr, err = pcall(function()
    DevEnv.load(cfg, parsed, layout)
    -- simulate a newer flow clearing/replacing the workspace mid-probe
    local orig = Ssh.run_script_clean
    local first = true
    Ssh.run_script_clean = function(c, p, script, o)
      local res = orig(c, p, script, o)
      if first then
        first = false
        DevEnv.clear()
      end
      return res
    end
    local snapshot = DevEnv.resolve(cfg, parsed, layout)
    Ssh.run_script_clean = orig
    eq(snapshot, nil, 'the stale resolution is discarded')
    eq(DevEnv._state().snapshot, nil)
  end)
  restore()
  DevEnv.clear()
  if not okr then
    error(err, 0)
  end
end)

T.describe('devenv: an older refresh cannot clobber a newer selection', function()
  local cfg, parsed, layout = fixture()
  DevEnv.clear()
  local restore = mock_remote({
    python = { code = 0, stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\n' },
  })
  local okr, err = pcall(function()
    DevEnv.load(cfg, parsed, layout)
    local orig = Ssh.run_script_clean
    local nested = false
    Ssh.run_script_clean = function(c, p, script, o)
      if not nested and script:find("MODE='auto'", 1, true) then
        nested = true
        local snap, serr = DevEnv.select(
          { cfg = cfg, parsed = parsed, layout = layout, control = nil },
          { action = 'set', language = 'python', value = '~/venvs/second' }
        )
        eq(serr, nil, tostring(serr))
        ok(snap ~= nil)
        eq(snap.env.VIRTUAL_ENV, '/home/me/venvs/second')
      end
      return orig(c, p, script, o)
    end

    -- The outer refresh started first but finishes last; its result must be
    -- discarded instead of invalidating the newer explicit selection.
    local stale, rerr = DevEnv.select(
      { cfg = cfg, parsed = parsed, layout = layout, control = nil },
      { action = 'refresh' }
    )
    Ssh.run_script_clean = orig
    eq(stale, nil)
    eq(rerr, nil)
    local st = DevEnv._state()
    eq(st.snapshot.env.VIRTUAL_ENV, '/home/me/venvs/second', 'the newer selection wins')
    eq(st.intents.python, { mode = 'path', path = '~/venvs/second' })
    eq(st.pending, 0, 'no selection is left pending')
  end)
  restore()
  DevEnv.clear()
  if not okr then
    error(err, 0)
  end
end)

--------------------------------------------------------- status output

T.describe('devenv.status_lines: active / off / not detected / server', function()
  local snapshot = {
    dest = 'me@host',
    workspace = '/home/me/app',
    workspace_profile = '/p',
    env = { VIRTUAL_ENV = '/home/me/app/.venv' },
    unset = { PYTHONHOME = true },
    path_prepend = { '/home/me/.nvm/versions/node/v20.18.1/bin', '/home/me/app/.venv/bin' },
    environments = {
      python = {
        intent = 'auto',
        status = 'active',
        venv = '/home/me/app/.venv',
        bin_dir = '/home/me/app/.venv/bin',
        source = '.venv',
      },
      node = {
        intent = '20.18.1',
        status = 'active',
        bin_dir = '/home/me/.nvm/versions/node/v20.18.1/bin',
        manager = 'nvm',
      },
    },
    warnings = {},
    applied = true,
  }
  local lines = table.concat(DevEnv.status_lines(snapshot, { control = { ch = 1 } }), '\n')
  ok(lines:find('python: auto -> /home/me/app/.venv (source: .venv)', 1, true) ~= nil)
  ok(lines:find('VIRTUAL_ENV=/home/me/app/.venv', 1, true) ~= nil)
  ok(
    lines:find('node: 20.18.1 -> /home/me/.nvm/versions/node/v20.18.1/bin (manager: nvm)', 1, true)
      ~= nil
  )
  ok(lines:find('server: applied at attach', 1, true) ~= nil)

  snapshot.applied = false
  lines = table.concat(DevEnv.status_lines(snapshot, { control = { ch = 1 } }), '\n')
  ok(lines:find('server: not updated', 1, true) ~= nil)

  snapshot.applied = nil
  lines = table.concat(DevEnv.status_lines(snapshot, {}), '\n')
  ok(lines:find('applies on the next attach', 1, true) ~= nil)

  snapshot.environments.python = { intent = 'off', status = 'off' }
  snapshot.environments.node = { intent = 'auto', status = 'not_detected' }
  lines = table.concat(DevEnv.status_lines(snapshot, {}), '\n')
  ok(lines:find('python: off', 1, true) ~= nil)
  ok(lines:find('node: auto -> not detected', 1, true) ~= nil)

  local corrupt = DevEnv.status_lines(nil, {
    workspace = '/ws',
    store = { corrupt = true, reason = 'bad json' },
  })
  ok(table.concat(corrupt, '\n'):find('invalid (bad json)', 1, true) ~= nil)
end)

---------------------------------------------------- remote sh templates

T.describe('devenv remote scripts: render completely and pass sh -n', function()
  local layout = assert(require('sshdev.layout').build({
    home = '/home/me',
    hostname = 'desk',
    nvim_version = 'v0.12.4',
    config_hash = '0123456789abcdef',
    workspace = '/home/me/app',
    token = 't',
  }))
  local vars = {
    WS_PROFILE = layout.workspace_profile,
    ROOT = layout.root,
    TOKEN = 'feedbeef',
    PY_MODE = 'auto',
    PY_WS = layout.workspace,
    PY_VENV = layout.workspace .. '/.venv',
    NODE_WS = layout.workspace,
    NODE_VERSION = '20.18.1',
    HOME_DIR = layout.home,
    DEVENV_TMP = layout.workspace_profile .. '/devenv.json.tmp-feedbeef',
    DEVENV_FILE = layout.devenv_file,
  }
  local names = {
    'devenv_fetch',
    'devenv_prepare',
    'devenv_store',
    'python_probe',
    'node_declaration',
    'node_resolve',
  }
  local dir = vim.fs.joinpath(vim.fn.stdpath('cache'), 'sshdev-test-devenv-sh')
  Util.rmrf(dir)
  for _, name in ipairs(names) do
    local text = Util.render(Scripts._templates[name], vars)
    not_ok(text:find('{{', 1, true) ~= nil, 'no placeholder left in ' .. name)
    local f = vim.fs.joinpath(dir, name .. '.sh')
    write_file(f, text)
    if vim.fn.executable('sh') == 1 then
      local res = vim.system({ 'sh', '-n', f }, { text = true }):wait()
      eq(res.code, 0, ('sh -n %s: %s'):format(name, tostring(res.stderr)))
    end
  end
  Util.rmrf(dir)
end)

T.describe('devenv remote scripts execute against a fixture', function()
  if vim.fn.executable('sh') ~= 1 then
    print('  SKIP: no POSIX sh in PATH')
    return
  end
  local base = vim.fs.abspath('tests/.tmp/devenv-remote')
  Util.rmrf(base)
  local ws = base .. '/workspace'
  local profile = base .. '/root/workspace-profiles/--desk--ws--'
  local root = base .. '/root'
  local dir = vim.fs.joinpath(vim.fn.stdpath('cache'), 'sshdev-test-devenv-run')
  Util.rmrf(dir)
  local function run(name, vars)
    local f = vim.fs.joinpath(dir, name .. '.sh')
    write_file(f, Util.render(Scripts._templates[name], vars))
    return vim.system({ 'sh', f }, { text = true }):wait()
  end

  -- Python: a real fixture venv structure (executable script as bin/python)
  Util.mkdir_p(ws .. '/.venv/bin')
  write_file(ws .. '/.venv/pyvenv.cfg', 'home = /usr\n')
  write_file(ws .. '/.venv/bin/python', '#!/bin/sh\nprintf "Python 3.12.4\\n"\n')
  uv.fs_chmod(ws .. '/.venv/bin/python', 493)
  local res = run('python_probe', { PY_MODE = 'auto', PY_WS = ws, PY_VENV = ws .. '/.venv' })
  eq(res.code, 0, tostring(res.stderr))
  local kv = Util.parse_keyvals(res.stdout)
  eq(kv.PYTHON, 'ok')
  eq(kv.VENV, ws .. '/.venv')
  eq(kv.VERSION, 'Python 3.12.4')

  -- broken auto venv is a distinct marker, not success
  write_file(ws .. '/broken/pyvenv.cfg', '')
  res = run(
    'python_probe',
    { PY_MODE = 'auto', PY_WS = ws .. '/broken', PY_VENV = ws .. '/broken/.venv' }
  )
  eq(Util.parse_keyvals(res.stdout).PYTHON, 'absent')

  -- Node declaration: .nvmrc wins over .node-version
  write_file(ws .. '/.nvmrc', 'v20.18.1\n')
  write_file(ws .. '/.node-version', '21.0.0\n')
  res = run('node_declaration', { NODE_WS = ws, TOKEN = 'feedbeef' })
  eq(Util.parse_keyvals(res.stdout).DECL, '.nvmrc')
  eq(Util.extract_marked(res.stdout, 'feedbeef'), 'v20.18.1', 'exact declaration content')

  -- nvm: fixture install with one exact version
  local nvm = base .. '/home/.nvm/versions/node/v20.18.1/bin'
  Util.mkdir_p(nvm)
  write_file(nvm .. '/node', '#!/bin/sh\nprintf "v20.18.1\\n"\n')
  uv.fs_chmod(nvm .. '/node', 493)
  res = run('node_resolve', { NODE_VERSION = '20.18.1', HOME_DIR = base .. '/home' })
  eq(res.code, 0, tostring(res.stderr))
  kv = Util.parse_keyvals(res.stdout)
  eq(kv.NODE, 'ok')
  eq(kv.BIN_DIR, nvm)
  eq(kv.NODE_VERSION, 'v20.18.1')

  res = run('node_resolve', { NODE_VERSION = '99.0.0', HOME_DIR = base .. '/home' })
  eq(Util.parse_keyvals(res.stdout).ERROR, 'not-installed')

  -- atomic devenv.json install: temp -> chmod 0600 -> rename
  Util.mkdir_p(profile)
  local tmp = profile .. '/devenv.json.tmp-feedbeef'
  write_file(tmp, '{"version":1}\n')
  res = run('devenv_store', {
    ROOT = root,
    WS_PROFILE = profile,
    DEVENV_TMP = tmp,
    DEVENV_FILE = profile .. '/devenv.json',
  })
  eq(res.code, 0, tostring(res.stderr))
  eq(Util.parse_keyvals(res.stdout).DEVENV, 'ok')
  eq(read_file(profile .. '/devenv.json'), '{"version":1}\n')
  if vim.fn.has('win32') == 0 then
    eq(uv.fs_stat(profile .. '/devenv.json').mode % 512, 384, 'devenv.json is 0600')
  end

  Util.rmrf(base)
  Util.rmrf(dir)
end)

--------------------------------------------------------- prologue wiring

T.describe('devenv: the script prologue carries the selected runtime last', function()
  DevEnv.clear()
  local cfg, parsed, layout = fixture()
  local restore = mock_remote({
    devenv = '{"version":1,"python":{"mode":"path","path":".venv"}}',
    python = { code = 0, stdout = 'SSHDEV:PYTHON=ok\nSSHDEV:VENV=/home/me/app/.venv\n' },
  })
  local okr, err = pcall(function()
    local snapshot = DevEnv.prepare(cfg, parsed, layout)
    ok(snapshot ~= nil)
    local prologue = Ssh.script_prologue(cfg, parsed)
    local devenv_at = prologue:find('development environment', 1, true)
    local path_at = prologue:find('expose login-shell tool dirs', 1, true)
    ok(devenv_at ~= nil, 'the DevEnv fragment is present')
    ok(path_at ~= nil and path_at < devenv_at, 'DevEnv is after the remote PATH augmentation')
    ok(prologue:find("export VIRTUAL_ENV='/home/me/app/.venv'", 1, true) ~= nil)
    ok(prologue:find('/home/me/app/.venv/bin', 1, true) ~= nil)

    local clean = Ssh.clean_script_prologue(cfg, parsed)
    eq(clean:find('development environment', 1, true), nil, 'DevEnv probes use the clean prologue')
    ok(
      clean:find('expose login-shell tool dirs', 1, true) ~= nil,
      'the clean prologue still keeps remote_path_prepend'
    )

    -- another workspace on the same destination must not inherit this one
    local other = Util.parse_dest('me@host:2222')
    other.workspace_profile = '/home/me/.sshdev.nvim/workspace-profiles/--other--'
    eq(Ssh.script_prologue(cfg, other):find('development environment', 1, true), nil)
  end)
  restore()
  DevEnv.clear()
  if not okr then
    error(err, 0)
  end
end)

---DevEnv state is global; leave the suite in the clean state.
DevEnv.clear()
