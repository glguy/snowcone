-- The UI on standard input that has ended, run as:
-- : | snowcone FILE >/dev/null

local function check(ok, what)
    if ok then return end
    snowcone.shutdown()
    io.stderr:write('not ok - ', what, '\n')
    os.exit(1)
end

snowcone.setmodule(function() end)
snowcone.start_ui()

check(tostring(1.5) == '1.5', 'a number is written with a point')

local before = os.clock()
snowcone.newtimer():start(500, function()
    check(os.clock() - before < 0.25, 'input that has ended is not waited for again')
    snowcone.shutdown()
end)
