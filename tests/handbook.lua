-- The handbook's examples, for the tests that run them
-- (hub/test-handbook.lua and terminal/handbook.lua).
--
--   local handbook = dofile(here .. '/../handbook.lua')
--   local page = handbook.read 'libraries/mytoml.adoc'
--   handbook.load(page.lua, env)()
--
-- An example is a [source,lua] or [source,toml] block. One that isn't
-- meant to run has a comment above it that says why:
--
--   // not run: a form to fill in

local M = {}

local here = debug.getinfo(1, 'S').source:match '^@(.*)/[^/]*$' or '.'
M.pages = require 'pl.path'.abspath(here .. '/../docs/modules/ROOT/pages')

---@class handbook.Example
---@field page string the page's path under pages/
---@field line integer the line its code starts on
---@field code string
---@field skip string|nil why it isn't run

---@class handbook.Page
---@field name string
---@field lua handbook.Example[]
---@field toml handbook.Example[]

--- A page's examples, in order.
---@param name string the page's path under pages/
---@return handbook.Page
function M.read(name)
    local lines = {}
    for line in io.lines(M.pages .. '/' .. name) do table.insert(lines, line) end

    local page = {name = name, lua = {}, toml = {}}
    local i, skip = 1, nil
    while i <= #lines do
        local reason = lines[i]:match '^// not run: *(.+)$'
        if reason then
            skip = reason
        elseif lines[i]:find '^%[source' then
            local list = page[lines[i]:match '^%[source,(%a+)']
            assert(lines[i + 1] == '----', name .. ':' .. i .. ': no ---- after [source]')
            local first = i + 2
            i = first
            while lines[i] ~= '----' do
                assert(lines[i], name .. ':' .. first .. ': the block has no end')
                i = i + 1
            end
            if list then
                table.insert(list, {
                    page = name, line = first, skip = skip,
                    code = table.concat(lines, '\n', first, i - 1),
                })
            end
            skip = nil
        end
        i = i + 1
    end
    return page
end

--- One program of examples, each on the lines it has in the handbook, so
--- that an error names the page and line. before and after are code to put
--- around them, before on one line.
---@param examples handbook.Example[] of one page
---@param before string|nil
---@param after string|nil
---@return string
function M.source(examples, before, after)
    local parts, at = {}, 1
    for _, example in ipairs(examples) do
        table.insert(parts, string.rep('\n', example.line - at))
        if before then
            assert(not before:find '\n')
            table.insert(parts, before .. ' ')
            before = nil
        end
        table.insert(parts, example.code)
        at = example.line + select(2, example.code:gsub('\n', ''))
    end
    return table.concat(parts) .. '\n' .. (after or '')
end

--- Load examples of a page as one program, as M.source has it.
---@param examples handbook.Example[]
---@param env table
---@param after string|nil code to end it with, which sees its locals
---@return function
function M.load(examples, env, after)
    return assert(load(M.source(examples, nil, after), '@' .. examples[1].page, 't', env))
end

--- The prose of a page or notes file, without its code blocks and
--- monospace, a line at a time.
---@param filename string
---@return fun(): integer?, string? the line's number and text
function M.prose(filename)
    local next_line = io.lines(filename)
    local at, fence = 0, nil
    return function()
        for line in next_line do
            at = at + 1
            if fence then
                if line == fence then fence = nil end
            elseif line:find '^%-%-%-%-+$' or line:find '^%.%.%.%.+$' then
                fence = line
            elseif not line:find '^//' then
                return at, (line:gsub('`[^`]*`', ' '))
            end
        end
        assert(not fence, filename .. ': a block has no end')
    end
end

return M
