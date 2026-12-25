-- snowcone.replace_file and symlinks.
-- Run with:  snowcone tests/test-files.lua

local dir = os.tmpname()
assert(os.remove(dir))
assert(os.execute('mkdir ' .. dir))

local function contents(path)
    local f = io.open(path)
    if not f then return nil end
    local text = f:read 'a'
    f:close()
    return text
end

local function is_link(path) return (os.execute('test -L ' .. path)) end

local file, link = dir .. '/file', dir .. '/link'
assert(os.execute('ln -s file ' .. link))

local ok, err = snowcone.replace_file(link, 'text')
assert(not ok, 'a link to no file was replaced')
assert(err == link .. ': symlink to no file', err)
assert(is_link(link) and not contents(file))

assert(snowcone.replace_file(file, 'one'))
assert(snowcone.replace_file(link, 'two'))
assert(is_link(link) and contents(file) == 'two', 'the file a link names is replaced')

assert(os.execute('rm -r ' .. dir))
print 'ok'
