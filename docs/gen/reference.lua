-- Writes the handbook's generated reference partials from snowcone's own
-- descriptions, so that what the code says and what the book says can't
-- drift apart.
--
-- Run with:  snowcone docs/gen/reference.lua   (npm run gen, in docs/)
--
-- Configuration: one list of settings per table of settings in
-- hub/runtime/config_schema.lua, to partials/generated/config/NAME.adoc.
-- NAME is the table's path, with a oneOf alternative by its label
-- (networks.layers.tls); a table the schema uses in several places
-- (mention) is written once, under the first path in order of names, and
-- the others link to it. An entry gives what the schema knows: whether
-- it is required, its type, its default and the one-line purpose the
-- client also shows.
--
-- A page links to a setting as #cfg.PATH (#cfg.networks.layers.tls.pin)
-- and to a table of settings as #settings.NAME.
--
-- What the schema can't say goes in a notes file the generator reads,
-- partials/config-notes/NAME.adoc, beside the table it adds to:
--
--   // fields: a b c          the order of the entries; it names every field
--   // tag::a[] ... // end::a[]                  more about field a, after
--                                                its purpose, any length
--   // tag::a-default[] ... // end::a-default[]  a default the schema
--                                                can't hold, as `nick`,
--                                                on one line
--
-- Without `fields`, required fields come first, then the rest by name.
-- The run fails on a notes file for no table, a tag or field naming no
-- setting, and a table no page includes, so every setting is in the book.

local here = arg[0]:match '^(.*)/[^/]*$' or '.'
local root = here .. '/../..'
package.path = root .. '/?.lua;' .. root .. '/?/init.lua;' .. package.path

local dir = require 'pl.dir'
local file = require 'pl.file'
local path = require 'pl.path'

local schema = require 'hub.runtime.config_schema'

local module = path.abspath(here .. '/../modules/ROOT')
local pages = module .. '/pages'
local out = module .. '/partials/generated/config'
local notes_dir = module .. '/partials/config-notes'

local errors = {}
local function fail(fmt, ...) errors[#errors + 1] = string.format(fmt, ...) end

local function sorted_keys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys
end

---------------------------------------------------------------------------
-- The tables of settings, each named once

local tables = {} -- {name, schema}, in order of writing
local names = {}  -- schema -> name

-- Name every table of settings under `s`, which is named `name`
local function collect(s, name)
    if s.secret then return end -- a secret's forms are named once, below
    if s.fields then
        if names[s] then return end
        names[s] = name
        tables[#tables + 1] = {name = name, schema = s}
        for _, field in ipairs(sorted_keys(s.fields)) do
            collect(s.fields[field], name == 'file' and field or name .. '.' .. field)
        end
    end
    if s.elements then collect(s.elements, name) end
    if s.assocs then collect(s.assocs, name) end
    for _, alt in ipairs(s.oneOf or {}) do
        if alt.fields then collect(alt, name .. '.' .. alt.label) end
    end
end

collect(schema.file, 'file')
collect(schema.servers_file, 'servers-file')

-- The forms of a secret, and a private key's store, alike wherever taken
for _, alt in ipairs(schema.network.fields.layers.elements.oneOf) do
    if alt.label == 'tls' then
        for _, form in ipairs(alt.fields.client_key.oneOf) do
            if form.fields then
                local name = form.label == 'store' and 'private-key.store' or 'secret.' .. form.label
                names[form] = name
                tables[#tables + 1] = {name = name, schema = form}
            end
        end
    end
end

---------------------------------------------------------------------------
-- Where each table is included, so entries can link to it

-- An include directive starts its line; `\include::` shows one as text
local included = {} -- table name -> page path, relative to pages/
for _, page in ipairs(dir.getallfiles(pages, '*.adoc')) do
    local text = assert(file.read(page))
    local at = path.relpath(page, pages)
    for line in text:gmatch '[^\n]+' do
        local name = line:match '^include::partial%$generated/config/([^%[]+)%.adoc%['
        if name then
            if included[name] then
                fail('the settings of %s are included twice: %s and %s', name, included[name], at)
            end
            included[name] = at
        end
    end
end

-- A setting's anchor, and a table of settings' anchor
local function anchor(name) return 'cfg.' .. name end
local function table_anchor(name) return 'settings.' .. name end

-- A link to the table of settings `s`, wherever it is included
local function link(s, label)
    local name = names[s]
    local page = name and included[name]
    if not page then return label end
    return string.format('xref:%s#%s[%s]', page, table_anchor(name), label)
end

---------------------------------------------------------------------------
-- Notes files

local function read_notes(name)
    local text = file.read(notes_dir .. '/' .. name .. '.adoc')
    local notes = {tags = {}}
    if not text then return notes end
    local order = ('\n' .. text):match '\n// fields:([^\n]*)'
    if order then
        notes.order = {}
        for field in order:gmatch '%S+' do notes.order[#notes.order + 1] = field end
    end
    for tag in text:gmatch '// tag::([%w_%-]+)%[%]' do notes.tags[tag] = true end
    return notes
end

---------------------------------------------------------------------------
-- What a setting is, in words

local function literal(value)
    if type(value) == 'string' then return "`'" .. value .. "'`" end
    return '`' .. tostring(value) .. '`'
end

-- A type in words with its article, to follow "each"
local function a(phrase)
    if phrase:match '^one of' or phrase:match '^`' or phrase:match '^xref' then return phrase end
    return (phrase:match '^[aeiou]' and 'an ' or 'a ') .. phrase
end

local function words(list, conjunction)
    if #list <= 1 then return list[1] or '' end
    return table.concat(list, ', ', 1, #list - 1) .. ' ' .. conjunction .. ' ' .. list[#list]
end

-- The alternatives of a oneOf, when they are all tables of settings
local function table_alternatives(s)
    for _, alt in ipairs(s.oneOf) do
        if not alt.fields then return nil end
    end
    return s.oneOf
end

local function type_of(s)
    if s.secret then
        for _, alt in ipairs(s.oneOf) do
            if alt.label == 'store' then
                return 'xref:config/secrets.adoc#private-keys[private key]'
            end
        end
        return 'xref:config/secrets.adoc[secret]'
    end
    if s.oneOf then
        local alternatives = table_alternatives(s)
        local parts = {}
        for _, alt in ipairs(s.oneOf) do
            parts[#parts + 1] = alternatives and link(alt, alt.label) or type_of(alt)
        end
        return (alternatives and 'table: ' or '') .. words(parts, 'or')
    end
    if s.type == 'string' then
        if s.values then
            local values = {}
            for _, v in ipairs(sorted_keys(s.values)) do values[#values + 1] = literal(v) end
            return 'one of ' .. words(values, 'or')
        end
        local constant = s.pattern and s.pattern:match '^%^([%w%-]+)%$$'
        if constant then return literal(constant) end
        return s.expected and ('string (' .. s.expected .. ')') or 'string'
    elseif s.type == 'number' then
        local kind = s.integer and 'integer' or 'number'
        if s.minimum and s.maximum then
            return string.format('%s, %s to %s', kind, s.minimum, s.maximum)
        elseif s.minimum then
            return string.format('%s, at least %s', kind, s.minimum)
        end
        return kind
    elseif s.type == 'boolean' then
        return 'boolean'
    elseif s.type == 'table' then
        if s.elements then
            local e = s.elements
            if e.fields then return 'list of ' .. link(e, 'tables') end
            if e.oneOf and table_alternatives(e) then
                local kinds = {}
                for _, alt in ipairs(e.oneOf) do kinds[#kinds + 1] = link(alt, alt.label) end
                return 'list of tables: ' .. words(kinds, 'or')
            end
            if e.type == 'string' and not e.values and not (e.pattern and e.pattern:match '^%^[%w%-]+%$$') then
                return 'list of strings' .. (e.expected and ' (' .. e.expected .. ')' or '')
            end
            return 'list, each ' .. a(type_of(e))
        elseif s.assocs then
            local v = s.assocs
            if v.fields then return 'table of ' .. link(v, 'tables') .. ' by name' end
            return 'table by name, each ' .. a(type_of(v))
        elseif s.fields then
            return link(s, 'table')
        end
        return 'table'
    end
    return '?'
end

-- A schema doc as a sentence of AsciiDoc: a literal [[ in it, as in
-- `[[networks]]`, would otherwise be read as an anchor, and a key such
-- as C-n is set as a key
local function sentence(text)
    text = text:gsub('%[%[', '\\[[')
    text = text:gsub('%f[%w][CM]%-%w%f[%W]', 'kbd:[%0]')
    if text:match '[.!?]$' then return text end
    return text .. '.'
end

-- What else the schema knows of `field` of table `name`
local function extra(name, field)
    if name == 'networks.features' and schema.feature_requires[field] then
        local needs = {}
        for _, other in ipairs(schema.feature_requires[field]) do
            needs[#needs + 1] = string.format('<<%s,`%s`>>', anchor(name .. '.' .. other), other)
        end
        return 'requires ' .. words(needs, 'and')
    end
end

---------------------------------------------------------------------------
-- Writing a table

local function write_table(name, s)
    local notes = read_notes(name)
    local fields = sorted_keys(s.fields)

    local order = notes.order
    if order then
        local seen = {}
        for _, field in ipairs(order) do
            if not s.fields[field] then fail('%s: fields names %s, which is no setting', name, field) end
            seen[field] = true
        end
        for _, field in ipairs(fields) do
            if not seen[field] then fail('%s: fields leaves out %s', name, field) end
        end
    else
        order = {}
        for _, f in ipairs(fields) do if s.fields[f].required then order[#order + 1] = f end end
        for _, f in ipairs(fields) do if not s.fields[f].required then order[#order + 1] = f end end
    end
    for tag in pairs(notes.tags) do
        local field = tag:match '^(.-)%-default$' or tag
        if not s.fields[field] then fail('%s: notes tag %s names no setting', name, tag) end
    end

    local include = 'include::partial$config-notes/' .. name .. '.adoc[tag=%s]'
    local lines = {
        '// Generated by docs/gen/reference.lua from hub/runtime/config_schema.lua; do not edit.',
        '// Notes: partials/config-notes/' .. name .. '.adoc',
        string.format('[id=%s,role=settings]', table_anchor(name)),
    }
    local function add(line) lines[#lines + 1] = line end
    for _, field in ipairs(order) do
        local f = s.fields[field]
        local full = name == 'file' and field or name .. '.' .. field
        local meta = {}
        if f.required then meta[#meta + 1] = '*required*' end
        meta[#meta + 1] = type_of(f)
        meta[#meta + 1] = extra(name, field)
        add(string.format('[[%s]]`%s`::', anchor(full), field))
        add('+')
        add('--')
        add('[.setting-meta]')
        if type(f.default) == 'table' and not notes.tags[field .. '-default'] then
            fail('%s: the default of %s needs a %s-default tag', name, field, field)
        end
        if notes.tags[field .. '-default'] then
            add(table.concat(meta, ' · ') .. ' · default')
            add(string.format(include, field .. '-default'))
        else
            if f.default ~= nil then meta[#meta + 1] = 'default ' .. literal(f.default) end
            add(table.concat(meta, ' · '))
        end
        if f.doc then
            add('')
            add(sentence(f.doc))
        end
        if notes.tags[field] then
            add('')
            add(string.format(include, field))
        end
        add('--')
    end
    assert(file.write(out .. '/' .. name .. '.adoc', table.concat(lines, '\n') .. '\n'))
end

dir.makepath(out)
for _, old in ipairs(dir.getfiles(out, '*.adoc')) do os.remove(old) end

local written = {}
for _, t in ipairs(tables) do
    write_table(t.name, t.schema)
    written[t.name] = true
end

---------------------------------------------------------------------------
-- Checks

for _, notes in ipairs(dir.getfiles(notes_dir, '*.adoc')) do
    local name = path.basename(notes):gsub('%.adoc$', '')
    if not written[name] then fail('notes for %s, which is no table of settings', name) end
end
for _, t in ipairs(tables) do
    if not included[t.name] then fail('no page includes the settings of %s', t.name) end
end

print(string.format('%d tables of settings written', #tables))
if #errors > 0 then
    io.stderr:write(table.concat(errors, '\n'), '\n')
    os.exit(1)
end
