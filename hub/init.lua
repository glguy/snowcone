-- Entry point for `snowcone`, re-run by SIGUSR1 and /reload.
--
-- The C++ side reports a load error here by leaving curses mode, so this
-- file stays small and the real work happens in runtime/loader.lua, whose
-- errors are caught and logged without disturbing the running generation,
-- as an error loading that file is here.
--
-- Tests call this chunk with an options table (see runtime/loader.lua).

local given <const> = ...
local opts <const> = given or {}
local init <const> = opts.init or arg[0]
local root <const> = opts.root or init:match '^(.*)/[^/]*$' or '.'

-- Started as the program (not by a test, and not a reload): check the
-- command line while the terminal is still the shell's, then take it.
if given == nil and HUB == nil then
    local argv <const> = assert(loadfile(root .. '/runtime/argv.lua'))()
    local ok, parsed = pcall(argv.parse, arg)
    if not ok then
        io.stderr:write('snowcone: ', tostring(parsed), "\nTry 'snowcone --help'.\n")
        os.exit(2)
    end
    if parsed.help then
        io.write(argv.usage)
        return
    end
    snowcone.start_ui()
end

local ok <const>, loader <const> = pcall(function()
    return assert(loadfile(root .. '/runtime/loader.lua'))()
end)
if not ok then
    if HUB and HUB.current then
        HUB.current.routes['loader.failed'](loader)
        return false, loader
    end
    -- Nothing is running to show the error; let the client report it
    snowcone.shutdown()
    error(loader, 0)
end
return loader.reload(root, init, 'hub.app', opts)
