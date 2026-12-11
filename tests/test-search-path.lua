-- Modules are found only by absolute paths: none in the directory snowcone
-- was started from, which Lua's default ./?.lua and ./?.so would search.
-- Run with:  snowcone tests/test-search-path.lua

for _, field in ipairs {'path', 'cpath'} do
    local entries = 0
    for entry in package[field]:gmatch '[^;]+' do
        entries = entries + 1
        assert(entry:sub(1, 1) == '/', 'package.' .. field .. ' has a relative entry: ' .. entry)
    end
    assert(entries > 0, 'package.' .. field .. ' kept its absolute entries')
end

-- a module planted in the current directory is not found
local dir = os.tmpname()
os.remove(dir)
assert(os.execute('mkdir ' .. dir))
local f = assert(io.open(dir .. '/planted_module.lua', 'w'))
f:write 'return "loaded from the current directory"'
f:close()
-- the next child is started from dir; run it, and check it can't load the module
local script = dir .. '/check.lua'
f = assert(io.open(script, 'w'))
f:write [[assert(not pcall(require, 'planted_module'), 'loaded from the current directory')]]
f:close()

-- the binary named as this test was run, made absolute before the cd
local start = 'exe=$2; case $exe in /*) ;; *) exe=$PWD/$exe ;; esac; cd "$1" && exec "$exe" check.lua'
snowcone.execute('/bin/sh', {'-c', start, 'sh', dir, arg[-1]}, function(code, out, err)
    os.remove(script)
    os.remove(dir .. '/planted_module.lua')
    os.remove(dir)
    assert(code == 0, 'the child failed: ' .. tostring(code) .. ' ' .. tostring(out) .. tostring(err))
end)
