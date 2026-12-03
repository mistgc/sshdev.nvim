--- Parse Node version declarations (`.nvmrc` / `.node-version`).
---
--- Only one exact `X.Y.Z` line is accepted. Aliases and semver ranges are out
--- of scope for the first release; nothing read from a project file is ever
--- executed.

local M = {}

---@param line string
---@return string? version
---@return string? err
local function parse_version_token(line)
  if line:find('%s') then
    return nil, 'extra tokens after the version'
  end
  local version = line:gsub('^v', '')
  if not version:match('^%d+%.%d+%.%d+$') then
    return nil, 'expected an exact X.Y.Z version (aliases and ranges are not supported)'
  end
  return version, nil
end

---Parse declaration file content.
---@param text string|nil
---@return string? version
---@return string? err
function M.parse(text)
  if type(text) ~= 'string' then
    return nil, 'empty declaration'
  end
  local found
  for raw_line in (text .. '\n'):gmatch('([^\n]*)\n') do
    local line = vim.trim((raw_line:gsub('\r$', '')))
    if line ~= '' and line:sub(1, 1) ~= '#' then
      if found ~= nil then
        return nil, 'the declaration must contain exactly one version line'
      end
      found = line
    end
  end
  if not found then
    return nil, 'the declaration is empty'
  end
  return parse_version_token(found)
end

return M
