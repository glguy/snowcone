-- Records the client's input callbacks for tests-terminal, one line per
-- event on descriptor 3. C-d shuts down.
--
--   key a           a key, by its name (keys.hpp), with a space as \x20
--   focus true      the terminal gained (true) or lost (false) focus
--   paste 5 hello   a paste: its length, then its text with anything but
--                   printable ASCII as \xHH (only the ends past 64 bytes)
--   discarded 70006 a paste over the limit, by size
--   mouse 3 10 false
--   wheel 3 10 1    the wheel at row 3, column 10: 1 up, -1 down
--   resize 100 30   after SIGWINCH: tty_width, tty_height

local out = assert(io.open('/dev/fd/3', 'w'))
out:setvbuf 'line'

local function emit(...)
    local fields = table.pack(...)
    for i = 1, fields.n do fields[i] = tostring(fields[i]) end
    out:write(table.concat(fields, ' '), '\n')
end

local function show(text)
    local function escape(s)
        return (s:gsub('.', function(c)
            local b = c:byte()
            if b <= 0x20 or b >= 0x7f or c == '\\' then
                return string.format('\\x%02x', b)
            end
        end))
    end
    if #text <= 64 then return escape(text) end
    return escape(text:sub(1, 8)) .. '...' .. escape(text:sub(-8))
end

snowcone.setmodule(function(event, ...)
    if event == 'on_key' then
        local key = ...
        if key == 'C-d' then
            snowcone.shutdown()
        else
            emit('key', (key:gsub(' ', '\\x20')))
        end
    elseif event == 'on_focus' then
        emit('focus', ...)
    elseif event == 'on_paste' then
        local text, size = ...
        if text then emit('paste', #text, show(text)) else emit('discarded', size) end
    elseif event == 'on_mouse' then
        emit('mouse', ...)
    elseif event == 'on_wheel' then
        emit('wheel', ...)
    elseif event == 'on_resize' then
        emit('resize', tty_width, tty_height)
    end
end)

snowcone.start_ui()
emit 'ready'
