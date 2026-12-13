-- Checks the built handbook's links to anchors: Antora fails on a link to
-- a page that doesn't exist, but not on one to an anchor a page lacks.
--
-- Run with:  snowcone docs/gen/check-links.lua   (npm run check, in docs/)
--
-- Every href in out/docs to a local page with a #fragment must name a
-- page in the site and an id on that page. Fails, listing each broken
-- link, when one doesn't.

local here = arg[0]:match '^(.*)/[^/]*$' or '.'

local dir = require 'pl.dir'
local file = require 'pl.file'
local path = require 'pl.path'

local site = path.abspath(here .. '/../../out/docs')

local ids = {}   -- page path -> set of ids
local pages = {} -- page path -> its text
for _, page in ipairs(dir.getallfiles(site, '*.html')) do
    local text = assert(file.read(page))
    local set = {}
    for id in text:gmatch '%sid="([^"]+)"' do set[id] = true end
    ids[page], pages[page] = set, text
end

local broken = {}
for page, text in pairs(pages) do
    for target, fragment in text:gmatch 'href="([^"#:]*)#([^"]+)"' do
        local linked = target == '' and page or path.normpath(path.join(path.dirname(page), target))
        local set = ids[linked]
        if not set then
            broken[#broken + 1] = string.format('%s: %s, no page of the site',
                path.relpath(page, site), target)
        elseif not set[fragment] then
            broken[#broken + 1] = string.format('%s: #%s on %s',
                path.relpath(page, site), fragment, path.relpath(linked, site))
        end
    end
end

table.sort(broken)
if #broken > 0 then
    io.stderr:write('broken links:\n', table.concat(broken, '\n'), '\n')
    os.exit(1)
end
print('every anchor link resolves')
