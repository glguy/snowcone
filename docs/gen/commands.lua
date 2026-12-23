-- Writes the handbook's command reference from the commands snowcone
-- registers, so that the book lists every command with the usage and
-- help the client itself shows.
--
-- Run with:  snowcone docs/gen/commands.lua   (npm run gen, in docs/)
--
-- It boots snowcone without a terminal (the tests' stand-in for ncurses,
-- so the UI's commands load too) and no networks or plugins, and writes
-- one list per group, as /help groups them, to
-- partials/generated/commands/GROUP.adoc. An entry gives the command's
-- usage, whether it acts on a network, the feature it needs, its help
-- and its manual.
--
-- It also writes the index of every command by name, each with its help
-- and links to its entry and its group's page, to
-- partials/generated/command-index.adoc.
--
-- A page links to a command as #cmd.NAME on its group's page
-- (reference/commands/snotice.adoc#cmd.addwatch) and to a group as
-- #commands.GROUP. The index's rows are #cmd.NAME too.
--
-- More about a command goes in its group's notes file,
-- partials/command-notes/GROUP.adoc, in a tag named for the command:
--
--   // tag::addwatch[] ... // end::addwatch[]
--
-- The run fails on a notes file for no group, a tag naming no command of
-- its group, a group or index no page includes, and one included twice.

local here = arg[0]:match '^(.*)/[^/]*$' or '.'
local root = here .. '/../..'

local dir = require 'pl.dir'
local file = require 'pl.file'
local path = require 'pl.path'

local module = path.abspath(here .. '/../modules/ROOT')
local pages = module .. '/pages'
local out = module .. '/partials/generated/commands'
local index_out = module .. '/partials/generated/command-index.adoc'
local notes_dir = module .. '/partials/command-notes'

local errors = {}
local function fail(fmt, ...) errors[#errors + 1] = string.format(fmt, ...) end

---------------------------------------------------------------------------
-- The commands, from snowcone itself

dofile(root .. '/tests/hub/fake_ncurses.lua').install()
local init = path.abspath(root .. '/hub/init.lua')
assert(loadfile(init))({init = init, ui = true, strict = true, config = {}})
if not (HUB and HUB.current) then
    io.stderr:write('snowcone failed to load; see the error above\n')
    os.exit(1)
end

-- An error ends the run: left to itself, it would leave the run waiting
-- on the timers snowcone started
local ok, err = xpcall(function()
    local groups = {} -- group -> commands, by name
    for _, cmd in pairs(HUB.current.commands) do
        local group = cmd.group or 'other'
        groups[group] = groups[group] or {}
        table.insert(groups[group], cmd)
    end
    for _, list in pairs(groups) do
        table.sort(list, function(x, y) return x.name < y.name end)
    end

    ---------------------------------------------------------------------------
    -- Where each group is included

    local included = {} -- group -> page path, relative to pages/
    local titles = {} -- group -> its page's title
    local index_at -- the page of the index
    for _, page in ipairs(dir.getallfiles(pages, '*.adoc')) do
        local text = assert(file.read(page))
        local at = path.relpath(page, pages)
        for line in text:gmatch '[^\n]+' do
            local group = line:match '^include::partial%$generated/commands/([^%[]+)%.adoc%['
            if group then
                if included[group] then
                    fail('the commands of %s are included twice: %s and %s', group, included[group], at)
                end
                included[group] = at
                titles[group] = text:match '^= ([^\n]+)'
            elseif line:find '^include::partial%$generated/command%-index%.adoc%[' then
                if index_at then fail('the index of commands is included twice: %s and %s', index_at, at) end
                index_at = at
            end
        end
    end

    ---------------------------------------------------------------------------
    -- Writing a group

    -- Usages and help are plain text written for the help view, full of
    -- brackets, bars, plus signs and asterisks that AsciiDoc would read, so
    -- they go into the page as HTML, untouched
    local function html(text)
        return (text:gsub('[&<>]', {['&'] = '&amp;', ['<'] = '&lt;', ['>'] = '&gt;'}))
    end

    local function passthrough(markup)
        assert(not markup:find('+++', 1, true), 'a passthrough holds +++')
        return '+++' .. markup .. '+++'
    end

    local function sentence(text)
        if text:match '[.!?]$' then return text end
        return text .. '.'
    end

    -- In a table's cell, where a bar would end it
    local function cell(text)
        return passthrough((text:gsub('|', '&#124;')))
    end

    -- A link to a command's entry, or nothing to link to: a group no page
    -- includes fails the run below. The site's style shows code in a link
    -- like any other code, so where names are only links, they are plain.
    local function command_link(name, plain)
        local group = HUB.current.commands[name].group or 'other'
        return string.format(plain and 'xref:%s#cmd.%s[/%s]' or 'xref:%s#cmd.%s[`/%s`]',
            included[group] or '', name, name)
    end

    -- A command's manual (hub.CommandManual) between its help and notes,
    -- and its related commands after them
    local function add_terms(add, title, rows)
        add('')
        add('.' .. title)
        add('[caption="",cols="2,3"]')
        add('|===')
        for _, row in ipairs(rows) do
            add(string.format('|%s |%s', cell('<code>' .. html(row[1]) .. '</code>'), cell(html(row[2]))))
        end
        add('|===')
    end

    local function add_manual(add, manual)
        for _, paragraph in ipairs(manual.text or {}) do
            add('')
            add(passthrough(html(paragraph)))
        end
        if manual.examples then add_terms(add, 'Examples', manual.examples) end
        for _, section in ipairs(manual.sections or {}) do add_terms(add, section.title, section) end
    end

    local function add_related(add, manual)
        if not manual.see then return end
        local links = {}
        for _, name in ipairs(manual.see) do
            table.insert(links, command_link(name))
        end
        add('')
        add('See also ' .. table.concat(links, ', ') .. '.')
    end

    local function read_tags(group)
        local text = file.read(notes_dir .. '/' .. group .. '.adoc')
        local tags = {}
        for tag in (text or ''):gmatch '// tag::([%w_%-]+)%[%]' do tags[tag] = true end
        return tags
    end

    local function write_group(group, list)
        local tags = read_tags(group)
        local names = {}
        for _, cmd in ipairs(list) do names[cmd.name] = true end
        for tag in pairs(tags) do
            if not names[tag] then fail('%s: notes tag %s names no command of the group', group, tag) end
        end

        local lines = {
            '// Generated by docs/gen/commands.lua from the commands snowcone registers; do not edit.',
            '// Notes: partials/command-notes/' .. group .. '.adoc',
            string.format('[id=commands.%s,role=settings]', group),
        }
        local function add(line) lines[#lines + 1] = line end
        for _, cmd in ipairs(list) do
            local usage = '/' .. cmd.name .. (cmd.usage and ' ' .. cmd.usage or '')
            local meta = {}
            if cmd.scope == 'net' then
                meta[#meta + 1] = 'xref:reference/commands.adoc#networks[on a network]'
            end
            if cmd.feature then
                meta[#meta + 1] = string.format('needs xref:config/networks.adoc#cfg.networks.features.%s[`%s`]',
                    cmd.feature, cmd.feature)
            end
            add(string.format('[[cmd.%s]]%s::', cmd.name, passthrough('<code>' .. html(usage) .. '</code>')))
            add('+')
            add('--')
            if meta[1] then
                add('[.setting-meta]')
                add(table.concat(meta, ' · '))
                add('')
            end
            add(passthrough(html(sentence(cmd.help or ''))))
            local manual = cmd.manual or {}
            add_manual(add, manual)
            if tags[cmd.name] then
                add('')
                add(string.format('include::partial$command-notes/%s.adoc[tag=%s]', group, cmd.name))
            end
            add_related(add, manual)
            add('--')
        end
        assert(file.write(out .. '/' .. group .. '.adoc', table.concat(lines, '\n') .. '\n'))
    end

    -- Every command by name: its help, and its group's page by the title,
    -- less the "commands" they all end with
    local function write_index()
        local names = {}
        for name in pairs(HUB.current.commands) do table.insert(names, name) end
        table.sort(names)
        local lines = {
            '// Generated by docs/gen/commands.lua from the commands snowcone registers; do not edit.',
            '[cols="2,6,2",options="header"]',
            '|===',
            '|Command |What it does |Group',
        }
        for _, name in ipairs(names) do
            local cmd = HUB.current.commands[name]
            local group = cmd.group or 'other'
            table.insert(lines, string.format('|[[cmd.%s]]%s |%s |xref:%s[%s]', name, command_link(name, true),
                cell(html(sentence(cmd.help or ''))), included[group] or '',
                (titles[group] or group):gsub(' commands$', '')))
        end
        table.insert(lines, '|===')
        assert(file.write(index_out, table.concat(lines, '\n') .. '\n'))
    end

    dir.makepath(out)
    for _, old in ipairs(dir.getfiles(out, '*.adoc')) do os.remove(old) end

    local count, group_count = 0, 0
    for group, list in pairs(groups) do
        write_group(group, list)
        count = count + #list
        group_count = group_count + 1
    end
    write_index()

    ---------------------------------------------------------------------------
    -- Checks

    if path.isdir(notes_dir) then
        for _, notes in ipairs(dir.getfiles(notes_dir, '*.adoc')) do
            local group = path.basename(notes):gsub('%.adoc$', '')
            if not groups[group] then fail('command notes for %s, which is no group of commands', group) end
        end
    end
    for group in pairs(groups) do
        if not included[group] then fail('no page includes the commands of %s', group) end
    end

    if not index_at then fail 'no page includes the index of commands' end

    print(string.format('%d commands in %d groups written', count, group_count))
end, debug.traceback)
if not ok then
    io.stderr:write(tostring(err), '\n')
    os.exit(1)
end
if #errors > 0 then
    io.stderr:write(table.concat(errors, '\n'), '\n')
    os.exit(1)
end
os.exit(0)
