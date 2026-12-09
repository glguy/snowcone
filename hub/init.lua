-- Entry point for `snowcone`, re-run by SIGUSR1 and /reload.
--
-- The C++ side reports a load error here by leaving curses mode, so this
-- file stays small and the real work happens in runtime/loader.lua, whose
-- errors are caught and logged without disturbing the running generation.
--
-- Tests call this chunk with an options table (see runtime/loader.lua).

local given <const> = ...
local opts <const> = given or {}
local init <const> = opts.init or arg[0]
local root <const> = opts.root or init:match '^(.*)/[^/]*$' or '.'

-- Started as the program (not by a test, and not a reload): check the
-- command line while the terminal is still the shell's, then take it.
if given == nil and HUB == nil then
    local cmdline <const> = assert(loadfile(root .. '/runtime/cmdline.lua'))()
    local ok, parsed = pcall(cmdline.parse, arg)
    if not ok then
        io.stderr:write('snowcone: ', tostring(parsed), "\nTry 'snowcone --help'.\n")
        os.exit(2)
    end
    if parsed.help then
        io.write(cmdline.usage)
        return
    end
    snowcone.start_ui()
end

local loader <const> = assert(loadfile(root .. '/runtime/loader.lua'))()
return loader.reload(root, init, 'hub.app', opts)
