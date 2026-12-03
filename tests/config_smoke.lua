--- Integration smoke test: run after starting Neovim with config.nvim loaded
--- and this checkout installed as the `sshdev.nvim` pack plugin.
---
--- Run locally:
---   XDG_CONFIG_HOME=/tmp/... nvim --headless \
---     -c 'luafile tests/config_smoke.lua' \
---     -c 'lua if vim.g.sshdev_smoke_ok ~= true then os.exit(1) end' \
---     -c 'quitall!'
---
--- `SSHDEV_PLUGIN_ROOT` (optional) makes the test verify that the loaded
--- module is byte-for-byte the checkout, not the upstream pack plugin.

local failures = 0

local function check(cond, msg)
  if cond then
    print('ok   ' .. msg)
  else
    failures = failures + 1
    print('FAIL ' .. msg)
  end
end

-- config.nvim is actually active (options.lua sets these).
local config_dir = vim.fn.stdpath('config')
check(
  vim.fs.basename(config_dir) == 'nvim',
  'config.nvim is the active config (' .. config_dir .. ')'
)
check(
  vim.fn.filereadable(config_dir .. '/nvim-pack-lock.json') == 1,
  'config.nvim lockfile is present'
)
check(
  vim.o.number and not vim.o.swapfile and vim.o.tabstop == 4,
  'config.nvim options were applied'
)

-- plugin/sshdev.lua ran and registered the user commands.
check(vim.g.loaded_sshdev == true, 'plugin/sshdev.lua ran')
local commands = {
  'SshDevConnect',
  'SshDevAttach',
  'SshDevInstall',
  'SshDevSync',
  'SshDevStop',
  'SshDevStatus',
  'SshDevForward',
  'SshDevEnv',
  'SshDevDevenv',
  'SshDevHistory',
  'SshDevProfiles',
  'SshDevLog',
}
for _, name in ipairs(commands) do
  check(vim.fn.exists(':' .. name) == 2, ':' .. name .. ' is defined')
end

-- The module came from vim.pack's sshdev.nvim directory, not somewhere else.
local ok, sshdev = pcall(require, 'sshdev')
check(ok, 'require("sshdev") works' .. (ok and '' or (': ' .. tostring(sshdev))))
if ok then
  local source = debug.getinfo(sshdev.setup, 'S').source:gsub('^@', '')
  local pack_root =
    vim.fs.joinpath(vim.fn.stdpath('data'), 'site', 'pack', 'core', 'opt', 'sshdev.nvim')
  check(
    source:sub(1, #pack_root + 1) == pack_root .. '/',
    'sshdev loads from ' .. pack_root .. ' (' .. source .. ')'
  )

  local checkout_root = vim.env.SSHDEV_PLUGIN_ROOT
  if checkout_root and checkout_root ~= '' then
    local deployed_ok, deployed = pcall(vim.fn.readfile, source)
    local checkout_ok, checkout =
      pcall(vim.fn.readfile, vim.fs.joinpath(checkout_root, 'lua', 'sshdev', 'init.lua'))
    check(
      deployed_ok and checkout_ok and vim.deep_equal(deployed, checkout),
      'loaded plugin matches the checked-out commit'
    )
  end
end

-- :checkhealth sshdev must not report local-environment errors.
local health_ok, health_err = pcall(vim.cmd, 'checkhealth sshdev')
check(health_ok, 'checkhealth sshdev runs' .. (health_ok and '' or (': ' .. tostring(health_err))))
if health_ok then
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local text = table.concat(lines, '\n')
  check(text:find('sshdev.nvim', 1, true) ~= nil, 'health report mentions sshdev.nvim')

  local errors = {}
  for _, line in ipairs(lines) do
    local msg = line:match('^%s*%- ERROR%s+(.+)$')
    if msg then
      errors[#errors + 1] = msg
    end
  end
  check(
    #errors == 0,
    'health reports no errors' .. (#errors == 0 and '' or (': ' .. table.concat(errors, '; ')))
  )
end

-- The caller checks this flag because errors inside `:luafile` do not make
-- headless Neovim exit non-zero on their own.
vim.g.sshdev_smoke_ok = failures == 0
if not vim.g.sshdev_smoke_ok then
  print(('\n%d config integration check(s) failed'):format(failures))
  os.exit(1)
end
print('\nconfig integration: OK')
