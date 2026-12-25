-- For a script test that ends when it has nothing left to wait for, which
-- one whose callback never runs does too, and passes. From dofile, a
-- function that starts the watch, failing the script after a number of
-- seconds, a little under its timeout in ctest, and gives a function to call
-- at the script's end.

return function(seconds)
    WATCHDOG = snowcone.newtimer() -- kept: a collected timer never fires
    WATCHDOG:start(seconds * 1000, function() error('the script never reached its end', 0) end)
    return function() WATCHDOG:cancel() end
end
