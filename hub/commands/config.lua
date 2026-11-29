-- Editing the configuration file from inside hub: /set and /unset stage
-- changes (runtime/config_edit.lua), /config shows them in the detail
-- pane over the file, and saves or discards them.

local config      <const> = require 'hub.runtime.config'
local config_edit <const> = require 'hub.runtime.config_edit'
local dispatch    <const> = require 'hub.runtime.dispatch'
local log         <const> = require 'hub.runtime.log'

local M = {}

M.init_state = config_edit.init_state

local function staged(what)
    local n = #config_edit.changes()
    log.add('config', '%s; %d %s staged, /config shows them', what, n, n == 1 and 'change' or 'changes')
end

M.commands = {
    {
        name = 'config', spec = '$R', usage = '[save|discard]', group = 'client',
        help = 'Show the configuration file and its staged changes; save or discard them',
        fn = function(_, word)
            word = word:match '^%s*(.-)%s*$'
            if word == 'save' then
                config_edit.save()
                log.add('config', 'saved into %s; reloading', HUB.state.config.file)
            elseif word == 'discard' then
                config_edit.discard()
                log.add('config', 'staged changes discarded')
            elseif word ~= '' then
                error('config takes save or discard, not ' .. word, 0)
            else
                config_edit.refresh()
                dispatch.open_detail('config', nil, {})
            end
        end,
    },
    {
        name = 'set', spec = '$r', usage = 'KEY.PATH=value', group = 'client',
        help = 'Stage a change to the configuration file, as a command-line override is written',
        fn = function(_, text)
            local path, value = text:match '^%s*([^=%s]+)%s*=%s?(.*)$'
            if not path then
                error('set needs KEY.PATH=value', 0)
            end
            config_edit.set(path, config.parse_value(value))
            staged('set ' .. path)
        end,
    },
    {
        name = 'unset', spec = '$g', usage = 'KEY.PATH', group = 'client',
        help = 'Stage removing a setting from the configuration file',
        fn = function(_, path)
            config_edit.unset(path)
            staged('unset ' .. path)
        end,
    },
}

return M
