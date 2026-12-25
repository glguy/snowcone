-- The GitHub plugin (plugins/github) driven through hub: webhook requests
-- straight to its httpd handler, IRC through a fake transport, and client
-- commands through the command line. Needs luajson or dkjson;
-- without either the run exits with 77, which ctest reports as skipped, or
-- fails with SNOWCONE_REQUIRE_JSON set, as in CI.
--
-- Run with:  snowcone tests/hub/test-github.lua

local here = (arg and arg[0] or ''):match '^(.*)/[^/]*$' or '.'
local T = dofile(here .. '/lib.lua') -- hides what HUB_TEST_HIDE names

if not pcall(require, 'json') and not pcall(require, 'dkjson') then
    assert(not os.getenv 'SNOWCONE_REQUIRE_JSON', 'SNOWCONE_REQUIRE_JSON: no json or dkjson module')
    print('1..0 # SKIP no json or dkjson module')
    os.exit(77)
end

local FakeTransport = dofile(here .. '/fake_transport.lua')
local fake_ncurses = dofile(here .. '/fake_ncurses.lua')
local file = require 'pl.file'
local path = require 'pl.path'
local pretty = require 'pl.pretty'

fake_ncurses.install(120, 40)

-- The plugin and its event list in a directory of their own, so its saved
-- data stays out of the source tree
local source = path.join(here, '..', '..', 'plugins', 'github')
local dir = os.tmpname()
os.remove(dir)
path.mkdir(dir)
for _, name in ipairs {'github.lua', 'github.events.txt'} do
    assert(file.write(path.join(dir, name), assert(file.read(path.join(source, name)))))
end
local dat = path.join(dir, 'github.dat')

local REPO = 'Libera-Chat/rutile'
local SECRET = 'secret'

local function saved()
    return pretty.read(assert(file.read(dat)))
end

-- Boot hub with the plugin and one network, registered; returns the
-- connection, the httpd handler and what registration sent. The plugin
-- starts from saved data with these projects, or with opts.data in
-- place of all of it, or with no saved data when opts.data is false.
local function boot(projects, opts)
    local data = {
        credentials = {gh = SECRET, other = 'other secret'},
        projects = projects or {
            [REPO] = {
                channel = '#rutile',
                authorized = {gh = true},
                events = {
                    push = true,
                    ['issues:opened'] = true,
                    ['issue_comment:created'] = true,
                    ['pull_request:opened'] = true,
                    ['pull_request_review:submitted'] = true,
                },
                push_limit = 2,
            },
        },
        mutes = {},
        next_mute = 1,
        admins = {alice = true},
        port = 8123,
    }
    if opts and opts.data ~= nil then data = opts.data end
    if data then
        assert(file.write(dat, pretty.write(data)))
    else
        os.remove(dat)
    end

    local real = snowcone.start_httpd
    local listener
    snowcone.start_httpd = function(host, port, cb)
        listener = {host = host, port = port, cb = cb}
        return {close = function() end}
    end
    local fake = FakeTransport.new()
    local ok, err = pcall(T.boot, {ui = true, transport = fake, config = {
        plugins = {directory = dir, modules = {'github'},
                   custom = {github = {network = opts and opts.network or 'libera'}}},
        networks = {{id = 'libera', socket = {type = 'tcp', host = 'h', port = 1}, identity = {nick = 'me'}, features = {snotice = false, oper = false, admin = false, topology = false, chat = false}}},
    }})
    snowcone.start_httpd = real
    if not ok then error(err, 0) end

    local c = fake.last()
    local sent = T.register(c)
    return c, listener, sent
end

local function hex(bytes)
    return (bytes:gsub('.', function(ch) return string.format('%02x', ch:byte()) end))
end
local sha256 = myopenssl.get_digest 'sha256'

-- A JSON object from Lua values: strings, numbers, booleans, json_null,
-- arrays (tables with [1]) and objects
local json_null = {}
local function to_json(v)
    if v == json_null then return 'null' end
    local kind = type(v)
    if kind == 'string' then return (string.format('%q', v):gsub('\\\n', '\\n')) end
    if kind ~= 'table' then return tostring(v) end
    local parts = {}
    if v[1] ~= nil or next(v) == nil and getmetatable(v) == 'array' then
        for _, x in ipairs(v) do table.insert(parts, to_json(x)) end
        return '[' .. table.concat(parts, ',') .. ']'
    end
    for k, x in pairs(v) do table.insert(parts, string.format('%q:%s', k, to_json(x))) end
    return '{' .. table.concat(parts, ',') .. '}'
end
local function array(t) return setmetatable(t, {__metatable = 'array'}) end

local function payload(fields)
    local body = {
        repository = {full_name = REPO, name = 'rutile', owner = {login = 'Libera-Chat'}},
        sender = {login = 'glguy'},
    }
    for k, v in pairs(fields) do body[k] = v end
    return to_json(body)
end

-- Deliver a webhook signed for an authid; returns the status
local function deliver(listener, event, body, authid, secret)
    local signature = 'sha256=' .. hex(sha256:hmac(body, secret or SECRET))
    return (listener.cb('POST', '/notify/' .. (authid or 'gh'), body, {
        ['x-github-event'] = event,
        ['x-hub-signature-256'] = signature,
    }))
end

local function push(fields)
    local body = {
        ref = 'refs/heads/main', after = '0123456789abcdef', forced = false,
        compare = 'https://example.test/compare',
        head_commit = {id = '0123456789abcdef', message = 'head'},
        commits = array {},
    }
    for k, v in pairs(fields or {}) do body[k] = v end
    return payload(body)
end

-- Strip IRC formatting, to compare announcements as text
local function plain(line)
    return (line:gsub('\x03%d%d?', ''):gsub('[\x02\x0f\x1d\x1f]', ''))
end

local function plain_all(lines)
    local out = {}
    for i, line in ipairs(lines) do out[i] = plain(line) end
    return out
end

-- Send a private message from a nick logged in to the account of the
-- same name, or to none when account is false; returns the replies
local function from(c, account, text, target, nick)
    local tag = account and '@account=' .. account .. ' ' or ''
    nick = nick or account or 'nobody'
    c:recv(tag .. ':' .. nick .. '!u@host.example PRIVMSG ' .. (target or 'me') .. ' :' .. text)
    return plain_all(c:take())
end

-- Send a private message from the admin, alice
local function admin(c, text, target)
    return from(c, 'alice', text, target)
end

local function command(text)
    T.command(text)
end

T.case('starts on the saved port and joins the project channels', function()
    local _, listener, sent = boot()
    T.eq({listener.host, listener.port}, {'::1', 8123}, 'listener')
    local joined = false
    for _, line in ipairs(sent) do
        if line == 'JOIN #rutile' then joined = true end
    end
    T.ok(joined, 'joined at registration')
end)

T.case('requests are checked before anything is announced', function()
    local c, listener = boot()
    c:take()
    local body = push()
    T.eq(deliver(listener, 'push', body, 'gh', 'wrong'), 401, 'bad signature')
    T.eq(deliver(listener, 'push', body, 'nobody'), 401, 'unknown authid')
    T.eq(deliver(listener, 'push', body, 'other', 'other secret'), 403, 'authid not authorized for the project')
    T.eq(listener.cb('POST', '/notify/gh', body, {}), 400, 'missing headers')
    local signature = 'sha256=' .. hex(sha256:hmac(body, SECRET))
    T.eq(listener.cb('POST', '/notify/gh', body, {
        ['x-github-event'] = '../push', ['x-hub-signature-256'] = signature,
    }), 400, 'event that is not a name')
    T.eq(listener.cb('GET', '/notify/gh', '', {}), 405, 'GET on notify')
    T.eq(listener.cb('GET', '/', '', {}), 302, 'root redirects')
    T.eq(listener.cb('GET', '/robots.txt', '', {}), 200, 'robots.txt')
    T.eq(listener.cb('GET', '/elsewhere', '', {}), 404, 'unknown path')
    T.eq(c:take(), {}, 'nothing announced')
end)

T.case('pushes announce up to the push limit', function()
    local c, listener = boot()
    c:take()
    T.eq(deliver(listener, 'push', push {commits = array {
        {id = 'aaaaaaaaaaaa', message = 'first\nbody', author = {name = 'Eric', username = 'glguy'}},
        {id = 'bbbbbbbbbbbb', message = 'second', author = {name = 'Bob B'}},
        {id = 'cccccccccccc', message = 'third', author = {name = 'Eric', username = 'GLGuy'}},
    }}), 204, 'accepted')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] glguy pushed 3 commits to main 012345678: third'
            .. ' - https://example.test/compare',
        'NOTICE #rutile :... bbbbbbbbb: second (by Bob B)',
    }, 'head commit, then earlier ones up to the limit')
end)

T.case("show_repo off leaves the repository's name out", function()
    local c, listener = boot()
    c:take()
    local function announced()
        T.eq(deliver(listener, 'push', push()), 204, 'accepted')
        return plain_all(c:take())
    end
    local text = 'glguy pushed main 012345678: head - https://example.test/compare'
    T.eq(admin(c, 'set ' .. REPO .. ' show_repo off'), {'NOTICE alice :show_repo for ' .. REPO .. ' is now off'}, 'off')
    T.eq(saved().projects[REPO].show_repo, false, 'saved')
    T.eq(announced(), {'NOTICE #rutile :' .. text}, 'without the name')
    admin(c, 'set ' .. REPO .. ' show_repo on')
    T.eq(announced(), {'NOTICE #rutile :[' .. REPO .. '] ' .. text}, 'with it again')
end)

T.case('enabled off silences a project and keeps its events', function()
    local c, listener = boot()
    c:take()
    local events = saved().projects[REPO].events
    T.eq(admin(c, 'set ' .. REPO .. ' enabled off'), {'NOTICE alice :enabled for ' .. REPO .. ' is now off'},
        'off, staying in the channel')
    T.eq(deliver(listener, 'push', push()), 204, 'still accepted')
    T.eq(c:take(), {}, 'not announced')
    T.eq(saved().projects[REPO].events, events, 'events kept')
    T.eq(deliver(listener, 'push', push(), 'other', 'other secret'), 403, 'still only from its authids')
    admin(c, 'set ' .. REPO .. ' enabled on')
    T.eq(deliver(listener, 'push', push()), 204, 'accepted')
    T.eq(#c:take(), 1, 'announced again')
end)

T.case('a tag or a branch at an existing commit has no commits', function()
    local c, listener = boot()
    c:take()
    T.eq(deliver(listener, 'push', push {ref = 'refs/tags/v1.0', head_commit = {id = '0123', message = 'release'}}),
        204, 'tag accepted')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] glguy pushed tag v1.0 012345678: release - https://example.test/compare',
    }, 'tag announced')
    T.eq(deliver(listener, 'push', push {ref = 'refs/heads/new'}), 204, 'new branch accepted')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] glguy pushed new 012345678: head - https://example.test/compare',
    }, 'new branch announced')
end)

T.case('a push of one commit links to it and credits its author', function()
    local c, listener = boot()
    c:take()
    local fields = {commits = array {{
        id = 'aaaaaaaaaaaa', message = 'first', url = 'https://example.test/commit',
        author = {name = 'Bob B', username = 'bob'},
    }}}
    T.eq(deliver(listener, 'push', push(fields)), 204, 'accepted')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] glguy pushed 1 commit to main 012345678: first (by bob)'
            .. ' - https://example.test/commit',
    }, 'the commit')
    fields.forced = true
    T.eq(deliver(listener, 'push', push(fields)), 204, 'accepted')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] glguy force pushed 1 commit to main 012345678: first (by bob)'
            .. ' - https://example.test/compare',
    }, 'the comparison, when forced')
end)

T.case('actions on issues and PRs say what changed', function()
    local events = {}
    for _, action in ipairs {'labeled', 'unlabeled', 'assigned', 'unassigned', 'milestoned', 'demilestoned',
        'opened', 'closed'} do
        events['issues:' .. action] = true
        events['pull_request:' .. action] = true
    end
    for _, action in ipairs {'review_requested', 'review_request_removed', 'synchronize', 'ready_for_review',
        'converted_to_draft'} do
        events['pull_request:' .. action] = true
    end
    local c, listener = boot {[REPO] = {channel = '#rutile', authorized = {gh = true}, events = events}}
    c:take()
    local function check(event, fields, expected)
        T.eq(deliver(listener, event, payload(fields)), 204, event .. ':' .. fields.action)
        T.eq(plain_all(c:take()), {'NOTICE #rutile :[Libera-Chat/rutile] glguy ' .. expected}, expected)
    end
    local function issue(action, expected, fields)
        fields = fields or {}
        fields.action = action
        fields.issue = {number = 3, title = 'Bug', html_url = 'https://example.test/i', state_reason = fields.reason}
        check('issues', fields, expected .. ': Bug - https://example.test/i')
    end
    local function pr(action, expected, fields)
        fields = fields or {}
        fields.action = action
        fields.pull_request = {
            number = 7, title = 'Fix', html_url = 'https://example.test/p', draft = fields.draft or false,
            additions = 10, deletions = 2, base = {ref = 'main'},
        }
        check('pull_request', fields, expected .. ' - https://example.test/p')
    end

    issue('labeled', 'labeled issue #3 as help wanted', {label = {name = 'help wanted'}})
    issue('labeled', 'labeled issue #3', {label = json_null})
    issue('unlabeled', 'removed label bug from issue #3', {label = {name = 'bug'}})
    issue('assigned', 'assigned issue #3 to bob', {assignee = {login = 'bob'}})
    issue('unassigned', 'unassigned bob from issue #3', {assignee = {login = 'bob'}})
    issue('milestoned', 'added issue #3 to milestone 1.0', {milestone = {title = '1.0'}})
    issue('demilestoned', 'removed issue #3 from milestone 1.0', {milestone = {title = '1.0'}})
    issue('closed', 'closed issue #3 as not planned', {reason = 'not_planned'})
    issue('closed', 'closed issue #3 as duplicate', {reason = 'duplicate'})
    issue('closed', 'closed issue #3', {reason = json_null})

    pr('labeled', 'labeled PR #7 as bug: Fix', {label = {name = 'bug'}})
    pr('review_requested', 'requested review from bob on PR #7: Fix', {requested_reviewer = {login = 'bob'}})
    pr('review_requested', 'requested review from Core on PR #7: Fix', {requested_team = {name = 'Core'}})
    pr('review_request_removed', 'removed review request for bob on PR #7: Fix', {requested_reviewer = {login = 'bob'}})
    pr('synchronize', 'pushed to PR #7: Fix')
    pr('ready_for_review', 'marked PR #7 ready for review: Fix')
    pr('converted_to_draft', 'converted PR #7 to draft: Fix', {draft = true})
    pr('opened', 'opened PR #7: Fix (+10 -2 into main)')
    pr('opened', 'opened draft PR #7: Fix (+10 -2 into main)', {draft = true})
end)

T.case('comments are quoted without what they quote', function()
    local c, listener = boot()
    c:take()
    local function quoted(text)
        T.eq(deliver(listener, 'issue_comment', payload {
            action = 'created', issue = {number = 3, title = 'Bug'},
            comment = {body = text, html_url = 'https://example.test/c'},
        }), 204, 'accepted')
        return plain(c:take()[1]):match '%(Bug%): (.*) %- https://example.test/c$'
    end
    T.eq(quoted '> old\n> text\n\nI agree\nand more', 'I agree and more', 'quoted lines dropped')
    T.eq(quoted '<!-- a\ntemplate -->Broken <!-- x --> here', 'Broken here', 'HTML comments dropped')
    T.eq(quoted 'Broken <!-- x --> here <!-- open', 'Broken here <!-- open', 'one left open kept')
    local start = os.clock()
    quoted(string.rep('<!--', 16384))
    T.ok(os.clock() - start < 1, 'many left open take no time')
    T.eq(quoted 'a > b, `code`', 'a > b, `code`', 'the rest kept')
    T.eq(quoted '> only this', '> only this', 'kept when nothing else is left')
end)

T.case('null fields count as absent', function()
    local c, listener = boot()
    c:take()
    T.eq(deliver(listener, 'push', push {ref = 'refs/heads/gone', head_commit = json_null}), 204, 'deleted branch')
    T.eq(c:take(), {}, 'nothing announced for a deleted branch')
    T.eq(deliver(listener, 'pull_request_review', payload {
        action = 'submitted',
        pull_request = {number = 7, title = 'Fix'},
        review = {state = 'approved', body = json_null, html_url = 'https://example.test/r'},
    }), 204, 'review')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] glguy approved PR #7 (Fix) - https://example.test/r',
    }, 'a review without text')
end)

T.case('payloads without a repository are ignored', function()
    local c, listener = boot()
    c:take()
    T.eq(deliver(listener, 'organization', to_json {
        action = 'renamed', organization = {login = 'Libera-Chat'}, sender = {login = 'x'},
    }), 204, 'accepted')
    local lines = T.log_lines 'github'
    T.eq(lines[#lines], 'Ignoring organization: no repository', 'logged')
    T.eq(c:take(), {}, 'nothing announced')
    T.eq(T.log_lines 'error', {}, 'no errors')
end)

T.case('white space in a title becomes one space, and à stays whole', function()
    local c, listener = boot()
    c:take()
    T.eq(deliver(listener, 'issues', payload {
        action = 'opened',
        issue = {number = 3, title = 'voilà   un  été', html_url = 'https://example.test/i'},
    }), 204, 'accepted')
    T.ok(plain(c:take()[1]):find('voilà un été', 1, true), 'as written')
end)

T.case('long text is cut on a character boundary', function()
    local c, listener = boot()
    c:take()
    -- 'é' is two bytes; the 99th byte falls inside one
    local title = string.rep('a', 98) .. string.rep('é', 10)
    T.eq(deliver(listener, 'issues', payload {
        action = 'opened',
        issue = {number = 3, title = title, html_url = 'https://example.test/i'},
    }), 204, 'accepted')
    local line = c:take()[1]
    T.ok(utf8.len(line), 'valid UTF-8: ' .. line)
    T.ok(plain(line):find(string.rep('a', 98) .. '…', 1, true), 'cut before the split character')
end)

T.case('check suites name their branch, workflow runs their workflow, deploys count environments', function()
    local c, listener = boot {
        [REPO] = {
            channel = '#rutile',
            authorized = {gh = true},
            events = {['check_suite:completed'] = true, ['workflow_run:completed'] = true, deploy = true},
            push_limit = 1,
        },
    }
    c:take()
    T.eq(deliver(listener, 'check_suite', payload {
        action = 'completed',
        check_suite = {
            id = 1, head_branch = 'main', head_sha = '0123456789abcdef', conclusion = 'success',
            pull_requests = array {}, app = {id = 5, name = 'CI'},
        },
    }), 204, 'check suite')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] Check suite CI for main 012345678: success',
    }, 'the branch is named')

    T.eq(deliver(listener, 'workflow_run', payload {
        action = 'completed',
        workflow_run = {
            id = 1, workflow_id = 9, name = 'Build', head_branch = 'main', head_sha = '0123456789abcdef',
            head_repository = {full_name = REPO, owner = {login = 'Libera-Chat'}},
            conclusion = 'failure', pull_requests = array {{number = 7}},
            html_url = 'https://github.com/Libera-Chat/rutile/actions/runs/1',
        },
    }), 204, 'workflow run')
    T.eq(plain_all(c:take()), {
        'NOTICE #rutile :[Libera-Chat/rutile] Workflow Build for PR #7 012345678: failure \z
        - https://github.com/Libera-Chat/rutile/actions/runs/1',
    }, 'the workflow is named')

    for _, case in ipairs {{'prod', '1 environment'}, {'prod dev', '2 environments'}, {'a b c', '3 environments'}} do
        T.eq(deliver(listener, 'deploy', payload {environment = case[1]}), 204, 'deploy ' .. case[1])
        T.eq(plain_all(c:take()), {
            'NOTICE #rutile :[Libera-Chat/rutile] ' .. case[2] .. ' deployed: ' .. case[1],
        }, case[2])
    end
end)

T.case('the ci setting picks which runs are announced', function()
    local c, listener = boot {
        [REPO] = {
            channel = '#rutile', authorized = {gh = true},
            events = {['workflow_run:completed'] = true, ['workflow_run:requested'] = true},
        },
    }
    c:take()
    local id = 0
    local function run(conclusion, fields)
        id = id + 1
        local body = {
            id = id, workflow_id = 9, name = 'Build', head_branch = 'main', head_sha = '0123456789abcdef',
            conclusion = conclusion or json_null, pull_requests = array {}, html_url = 'https://example.test/run',
            head_repository = {full_name = REPO, owner = {login = 'Libera-Chat'}},
            head_commit = {message = 'Fix retry\n\nbody'},
        }
        for k, v in pairs(fields or {}) do body[k] = v end
        T.eq(deliver(listener, 'workflow_run', payload {
            action = conclusion and 'completed' or 'requested', workflow_run = body,
        }), 204, 'accepted')
        local lines = plain_all(c:take())
        T.ok(#lines <= 1, 'at most one line')
        return lines[1] and lines[1]:match '^NOTICE #rutile :%[Libera%-Chat/rutile%] Workflow Build (.*)$'
    end
    T.eq(admin(c, 'set ' .. REPO .. ' ci some'),
        {'NOTICE alice :bad ci: some, not all or failures'}, 'refused')
    admin(c, 'set ' .. REPO .. ' ci failures')
    T.eq(run 'success', nil, 'failures: no success')
    T.eq(run 'cancelled', nil, 'failures: no cancelled run')
    T.eq(run(), nil, 'failures: no requested run')
    T.eq(run 'failure', 'for main 012345678: failure - https://example.test/run', 'failures: a failure')
    T.eq(run 'timed_out', 'for main 012345678: timed out - https://example.test/run', 'failures: a timeout')

    admin(c, 'set ' .. REPO .. ' ci all')
    T.eq(run 'success', 'for main 012345678: success - https://example.test/run', 'all: a success')
    T.eq(run(), 'for main 012345678: requested - https://example.test/run', 'all: a requested run')
    T.eq(run('failure', {head_repository = {full_name = 'bob/rutile', owner = {login = 'bob'}}}),
        'for bob:main 012345678: failure - https://example.test/run', "a fork's branch of the same name")
    T.eq(run('failure', {head_repository = json_null}),
        'for commit 012345678: failure - https://example.test/run', 'a deleted fork is not us')
end)

T.case("GitHub's example payloads announce as they should", function()
    local HELLO = 'Codertocat/Hello-World'
    local hello = 'https://github.com/' .. HELLO
    local title = 'Update the README with new information.'
    local expected = {
        push = 'Codertocat pushed 1 commit to master 6113728f2: Initial commit - '
            .. hello .. '/commit/6113728f27ae82c7b1a177c8d03f9e96e0adf246',
        issues = 'Codertocat labeled issue #1 as bug: Spelling error in the README file - ' .. hello .. '/issues/1',
        issue_comment = 'Codertocat commented on issue #1 (Spelling error in the README file): '
            .. "You are totally right! I'll get this fixed right away. - "
            .. hello .. '/issues/1#issuecomment-492700400',
        commit_comment = 'Codertocat commented on commit 6113728f2: This is a really good change! :+1: - '
            .. hello .. '/commit/6113728f27ae82c7b1a177c8d03f9e96e0adf246#commitcomment-33548674',
        pull_request = 'Codertocat opened PR #2: ' .. title .. ' (+1 -1 into master) - ' .. hello .. '/pull/2',
        pull_request_review = 'Codertocat reviewed PR #2 (' .. title .. ') - '
            .. hello .. '/pull/2#pullrequestreview-237895671',
        pull_request_review_comment = 'Codertocat commented on PR #2 (' .. title
            .. '): Maybe you should use more emoji on this line. - ' .. hello .. '/pull/2#discussion_r284312630',
        check_suite = 'Check suite octocoders-linter for PR #2 ec26c3e57: success',
        workflow_run = 'Workflow  for PR #2 3484a3fb8: success - '
            .. 'https://github.com/octo-org/octo-repo/actions/runs/289782451',
    }
    local events = {
        push = true, ['issues:labeled'] = true, ['issue_comment:created'] = true, ['commit_comment:created'] = true,
        ['pull_request:opened'] = true, ['pull_request_review:submitted'] = true,
        ['pull_request_review_comment:created'] = true, ['check_suite:completed'] = true,
        ['workflow_run:completed'] = true,
    }
    local project = {channel = '#hello', authorized = {gh = true}, events = events, show_repo = false}
    local c, listener = boot {[HELLO] = project, ['octo-org/octo-repo'] = project}
    c:take()
    for event, text in pairs(expected) do
        local body = assert(file.read(path.join(here, 'fixtures', 'github', event .. '.json')))
        T.eq(deliver(listener, event, body), 204, event)
        T.eq(plain_all(c:take()), {'NOTICE #hello :' .. text}, event)
    end
end)

T.case('each kind of event announces as it should', function()
    local events = {}
    for _, event in ipairs {'push', 'commit_comment:created', 'commit_comment:edited',
        'issue_comment:created', 'issue_comment:edited', 'issues:closed', 'pull_request:closed',
        'pull_request_review:submitted', 'pull_request_review:dismissed',
        'pull_request_review_comment:created', 'pull_request_review_comment:deleted',
        'check_suite:completed'} do
        events[event] = true
    end
    local c, listener = boot {[REPO] = {channel = '#rutile', authorized = {gh = true}, events = events, push_limit = 1}}
    c:take()
    local function announce(event, fields)
        T.eq(deliver(listener, event, payload(fields)), 204, event)
        local lines = c:take()
        T.eq(#lines, 1, event .. ' announced once')
        return lines[1]:match '^NOTICE #rutile :(.*)$'
    end
    local pr = {number = 7, title = 'Fix', html_url = 'https://example.test/p', merged = true}
    local comment = {body = 'Looks\n  good', html_url = 'https://example.test/c', commit_id = '0123456789abcdef'}
    local prefix = '[Libera-Chat/\x02rutile\x02] \x02glguy\x02 '

    T.eq(deliver(listener, 'push', push {forced = true}), 204, 'force push')
    T.eq(c:take()[1], 'NOTICE #rutile :' .. prefix .. '\x02\x0308force pushed\x0f \x0302main\x0f '
        .. '\x1d012345678\x0f: head - https://example.test/compare', 'force push in yellow')

    T.eq(plain(announce('commit_comment', {action = 'created', comment = comment})),
        '[Libera-Chat/rutile] glguy commented on commit 012345678: Looks good - https://example.test/c',
        'commit comment')
    T.eq(plain(announce('commit_comment', {action = 'edited', comment = comment})),
        '[Libera-Chat/rutile] glguy edited comment on commit 012345678: Looks good - https://example.test/c',
        'edited commit comment')
    T.eq(plain(announce('issue_comment', {action = 'edited', comment = comment,
            issue = {number = 3, title = 'Bug'}})),
        '[Libera-Chat/rutile] glguy edited comment on issue #3 (Bug): Looks good - https://example.test/c',
        'edited issue comment')
    T.eq(plain(announce('pull_request_review_comment', {action = 'created', comment = comment, pull_request = pr})),
        '[Libera-Chat/rutile] glguy commented on PR #7 (Fix): Looks good - https://example.test/c',
        'review comment')
    T.eq(plain(announce('pull_request_review_comment', {action = 'deleted', comment = comment, pull_request = pr})),
        '[Libera-Chat/rutile] glguy deleted comment on PR #7 (Fix): Looks good - https://example.test/c',
        'deleted review comment')

    T.eq(plain(announce('pull_request_review', {action = 'submitted', pull_request = pr,
            review = {state = 'approved', body = 'Ship it', html_url = 'https://example.test/r'}})),
        '[Libera-Chat/rutile] glguy approved PR #7 (Fix): Ship it - https://example.test/r',
        'approval with text')
    T.eq(plain(announce('pull_request_review', {action = 'submitted', pull_request = pr,
            review = {state = 'commented', body = 'Hmm', html_url = 'https://example.test/r'}})),
        '[Libera-Chat/rutile] glguy reviewed PR #7 (Fix): Hmm - https://example.test/r',
        'review with text')
    T.eq(announce('pull_request_review', {action = 'submitted', pull_request = pr,
            review = {state = 'changes_requested', body = 'Needs a test', html_url = 'https://example.test/r'}}),
        prefix .. '\x02\x0308requested changes\x0f on PR #7 (Fix): Needs a test - https://example.test/r',
        'changes requested, in yellow')
    T.eq(plain(announce('pull_request_review', {action = 'dismissed', pull_request = pr,
            review = {state = 'dismissed', body = json_null, html_url = 'https://example.test/r'}})),
        '[Libera-Chat/rutile] glguy dismissed review on PR #7 (Fix) - https://example.test/r',
        'review without text')

    T.eq(announce('pull_request', {action = 'closed', pull_request = pr}),
        prefix .. '\x02\x0302merged\x0f PR #7: Fix - https://example.test/p', 'merged in blue')
    pr.merged = false
    T.eq(announce('pull_request', {action = 'closed', pull_request = pr}),
        prefix .. '\x02\x0304closed\x0f PR #7: Fix - https://example.test/p', 'closed unmerged in red')
    T.eq(plain(announce('issues', {action = 'closed',
            issue = {number = 3, title = 'Bug', html_url = 'https://example.test/i', state_reason = 'completed'}})),
        '[Libera-Chat/rutile] glguy resolved issue #3: Bug - https://example.test/i', 'resolved issue')

    local suite = {
        id = 1, head_sha = '0123456789abcdef', head_branch = 'main', pull_requests = array {},
        app = {id = 5, name = 'CI'},
    }
    for conclusion, shown in pairs {
        timed_out = '\x02\x0304timed out\x0f',
        action_required = '\x02action required\x0f',
        success = '\x02\x0303success\x0f',
    } do
        suite.conclusion = conclusion
        T.eq(announce('check_suite', {action = 'completed', check_suite = suite}),
            '[Libera-Chat/\x02rutile\x02] Check suite \x02CI\x02 for \x0302main\x0f \x1d012345678\x0f: ' .. shown,
            conclusion)
    end
end)

T.case('mutes', function()
    local c, listener = boot()
    c:take()
    T.eq(admin(c, 'mute project=' .. REPO .. ' pr=12a'), {'NOTICE alice :bad pr: 12a'}, 'bad pr refused')
    T.eq(admin(c, 'mute issue=x'), {'NOTICE alice :bad issue: x'}, 'bad issue refused')
    T.eq(admin(c, 'mute bogus'), {'NOTICE alice :syntax error near: bogus'}, 'syntax error')
    T.eq(admin(c, 'mute'), {'NOTICE alice :usage: mute key=value...'}, 'no criteria')
    T.eq(admin(c, 'mute days=1'), {'NOTICE alice :no criteria given'}, 'only a duration')
    T.eq(admin(c, 'mute pr=1 days=-1'), {'NOTICE alice :bad days: -1'}, 'negative days refused')
    T.eq(admin(c, 'mute pr=1 hours=1e999'), {'NOTICE alice :bad hours: 1e999'}, 'infinite hours refused')
    T.eq(admin(c, 'mute pr=1 days=1e308'), {'NOTICE alice :duration too long'}, 'overflowing days refused')
    T.eq(saved().mutes, {}, 'none of those saved')

    T.eq(admin(c, 'mute pr=12 days=1 hours=2'), {'NOTICE alice :Added mute 1'}, 'mute a PR')
    local mute = saved().mutes[1]
    T.eq(mute.rule, {pr = 12}, 'rule')
    T.ok(math.abs(mute.expire - os.time() - 26 * 3600) < 5, 'days and hours add up')

    -- a comment on the PR's conversation is an issue_comment
    T.eq(deliver(listener, 'issue_comment', payload {
        action = 'created',
        issue = {number = 12, title = 'PR', pull_request = {url = 'x'}},
        comment = {body = 'hi', html_url = 'https://example.test/c'},
    }), 204, 'comment')
    T.eq(c:take(), {}, 'muted')
    T.eq(deliver(listener, 'pull_request', payload {
        action = 'opened',
        pull_request = {
            number = 13, title = 'Other', html_url = 'https://example.test/p',
            additions = 1, deletions = 0, base = {ref = 'main'},
        },
    }), 204, 'another PR')
    T.eq(#c:take(), 1, 'not muted')

    T.eq(admin(c, 'mutes')[1]:match '^NOTICE alice :1: expire=1d2h', 'NOTICE alice :1: expire=1d2h', 'listed')
    T.eq(admin(c, 'unmute 1'), {'NOTICE alice :Removed mute 1'}, 'unmuted')
    T.eq(admin(c, 'unmute 1'), {'NOTICE alice :no such mute: 1'}, 'already gone')
    T.eq(admin(c, 'unmute'), {'NOTICE alice :usage: unmute id'}, 'no id')
    T.eq(admin(c, 'mutes'), {'NOTICE alice :No mutes'}, 'none left')
end)

T.case('expired mutes are dropped', function()
    local c, listener = boot()
    c:take()
    T.eq(admin(c, 'mute sender=glguy hours=0.0001'), {'NOTICE alice :Added mute 1'}, 'a short mute')
    -- an hour later
    local time = os.time
    ---@diagnostic disable-next-line: duplicate-set-field
    os.time = function(t) return t and time(t) or time() + 3600 end -- luacheck: ignore 122
    T.cleanup(function() os.time = time end) -- luacheck: ignore 122
    T.eq(admin(c, 'mutes'), {'NOTICE alice :No mutes'}, 'not listed once expired')
    T.eq(saved().mutes, {}, 'removed without an event arriving')
    T.eq(admin(c, 'mute sender=glguy hours=0.0001'), {'NOTICE alice :Added mute 2'}, 'another short mute')
    os.time = function(t) return t and time(t) or time() + 7200 end -- luacheck: ignore 122
    T.eq(deliver(listener, 'push', push()), 204, 'accepted')
    T.eq(#c:take(), 1, 'announced')
    T.eq(saved().mutes, {}, 'expired mute removed when an event arrives')
end)

T.case("a mute's event is a full name, or an event's name for all its actions", function()
    local c, listener = boot()
    c:take()
    T.eq(admin(c, 'mute event=issues:open'), {'NOTICE alice :unknown event: issues:open'}, 'misspelled action')
    T.eq(admin(c, 'mute event=isues'), {'NOTICE alice :unknown event: isues'}, 'misspelled event')
    T.eq(saved().mutes, {}, 'neither saved')

    local function issue(action)
        return deliver(listener, 'issues', payload {
            action = action,
            issue = {number = 3, title = 'Bug', html_url = 'https://example.test/i', state_reason = json_null},
        })
    end
    T.eq(admin(c, 'event_on ' .. REPO .. ' issues:closed'), {'NOTICE alice :Event enabled'}, 'closed on')

    T.eq(admin(c, 'mute event=issues:opened'), {'NOTICE alice :Added mute 1'}, 'one action')
    T.eq(issue 'opened', 204, 'opened')
    T.eq(c:take(), {}, 'muted')
    T.eq(issue 'closed', 204, 'closed')
    T.eq(#c:take(), 1, 'another action not muted')
    admin(c, 'unmute 1')

    T.eq(admin(c, 'mute event=issues'), {'NOTICE alice :Added mute 2'}, 'every action')
    T.eq(issue 'opened', 204, 'opened')
    T.eq(issue 'closed', 204, 'closed')
    T.eq(c:take(), {}, 'both muted')
    T.eq(deliver(listener, 'push', push()), 204, 'push')
    T.eq(#c:take(), 1, 'another event not muted')
end)

T.case('commands in private message', function()
    local c = boot()
    c:take()
    T.eq(admin(c, 'projects'), {'NOTICE alice :Projects: ' .. REPO}, 'projects')
    T.eq(from(c, false, 'projects', nil, 'alice'), {}, 'not without an account, whatever the nick')
    T.eq(from(c, 'someone', 'projects'), {}, 'not from an account that is no admin or manager')
    c:recv ':alice!u@libera/staff/alice PRIVMSG me :projects'
    T.eq(c:take(), {}, 'not for a staff cloak alone')
    T.eq(admin(c, 'projects', '#rutile'), {}, 'only private messages')
    T.eq(admin(c, 'projects', '@#rutile'), {}, 'not to some members of a channel either')
    T.eq(admin(c, 'projects', 'ME'), {'NOTICE alice :Projects: ' .. REPO}, 'our nick in any case')
    c:recv '@account=alice :me!u@h PRIVMSG bob :projects'
    T.eq(c:take(), {}, 'not our own to someone else, echoed or from another client of a bouncer')
    T.eq(admin(c, 'event_on ' .. REPO .. ' nope:nope'), {'NOTICE alice :unknown event: nope:nope'}, 'unknown event')
    T.eq(admin(c, 'event_on ' .. REPO .. ' star:created'), {'NOTICE alice :event not yet implemented: star:created'},
        'event without a formatter')
    T.eq(admin(c, 'event_on ' .. REPO .. ' issues:closed'), {'NOTICE alice :Event enabled'}, 'event on')
    T.ok(saved().projects[REPO].events['issues:closed'], 'saved')
    T.eq(admin(c, 'set ' .. REPO .. ' push_limit 5'), {'NOTICE alice :push_limit for ' .. REPO .. ' is now 5'},
        'push limit')
    T.eq(admin(c, 'set ' .. REPO .. ' push_limit 50'), {'NOTICE alice :bad push_limit: 50, not 1 to 20'}, 'bounds')
    T.eq(admin(c, 'set ' .. REPO .. ' push_limit'), {'NOTICE alice :usage: set repo setting value'}, 'missing value')
    T.eq(admin(c, 'set ' .. REPO .. ' push_limit many'), {'NOTICE alice :bad push_limit: many, not 1 to 20'},
        'limit not a number')
    T.eq(admin(c, 'set ' .. REPO .. ' show_repo maybe'), {'NOTICE alice :bad show_repo: maybe, not on or off'},
        'neither on nor off')
    T.eq(admin(c, 'set ' .. REPO .. ' channel #x'), {'NOTICE alice :no such setting: channel'},
        'only settings, not whatever else a project has')
    T.eq(admin(c, 'settings ' .. REPO), {
        'NOTICE alice :ci=all - Which check suites and workflow runs to announce: all or failures',
        'NOTICE alice :enabled=on - Announce the project; off keeps its events and settings for later: on or off',
        'NOTICE alice :push_limit=5 - How many lines one push may announce: 1 to 20',
        "NOTICE alice :show_repo=on - Start announcements with the repository's name: on or off",
    }, 'settings listed, with a default for one not set')
    T.eq(admin(c, 'HELP event_off'),
        {'NOTICE alice :event_off repo event[:action] - Stop announcing an event for a project'},
        'help for one command')
    T.eq(admin(c, 'set_port 1'), {}, 'client-only commands are not for admins')
    T.eq(admin(c, 'add_admin bob'), {}, 'nor is adding admins')
    T.ok(admin(c, 'help')[1]:find('Commands:', 1, true), 'help')

    -- many short names: separators count toward the 400 limit
    local lines = admin(c, 'list_events :')
    T.ok(#lines > 1, 'split over lines')
    for _, line in ipairs(lines) do
        local text = line:match '^NOTICE alice :(.*)$'
        T.ok(#text <= 400, 'line within 400: ' .. #text)
    end
end)

T.case('an event no longer in github.events.txt can still be turned off', function()
    local c = boot {[REPO] = {channel = '#rutile', authorized = {}, events = {['gone:away'] = true}, push_limit = 1}}
    c:take()
    T.eq(admin(c, 'event_off ' .. REPO .. ' gone:away'), {'NOTICE alice :Event disabled'}, 'turned off')
    T.eq(saved().projects[REPO].events, {}, 'saved')
    T.eq(admin(c, 'event_off ' .. REPO .. ' gone:away'), {'NOTICE alice :unknown event: gone:away'},
        'a misspelling is still caught')
end)

T.case('admins set projects up, and managers manage only theirs', function()
    local c, listener = boot()
    c:take()
    local function bob(text) return from(c, 'bob', text) end
    local OTHER = 'Libera-Chat/other'

    -- an admin sets up a project, its webhook and its manager over IRC
    T.eq(admin(c, 'add_project ' .. OTHER .. ' #other'), {'JOIN #other,#rutile', 'NOTICE alice :Added ' .. OTHER},
        'project added and its channel joined')
    T.eq(admin(c, 'set_credential hook s3cret'), {'NOTICE alice :Set the secret of hook'}, 'credential set')
    T.eq(saved().credentials.hook, 's3cret', 'and saved')
    T.eq(admin(c, 'authorize ' .. OTHER .. ' hook'), {'NOTICE alice :hook may announce ' .. OTHER}, 'authorized')
    T.eq(deliver(listener, 'push', payload {repository = {full_name = OTHER, name = 'other',
        owner = {login = 'Libera-Chat'}}}, 'hook', 's3cret'), 204, 'its webhook is accepted')

    T.eq(bob 'projects', {}, 'bob is no one yet')
    T.eq(admin(c, 'add_manager ' .. OTHER .. ' bob'), {'NOTICE alice :bob manages ' .. OTHER}, 'manager added')
    T.eq(saved().projects[OTHER].managers, {bob = true}, 'saved with the project')
    T.eq(bob('managers ' .. OTHER), {'NOTICE bob :Managers: bob'}, 'managers listed')

    -- bob manages his project, and only reads the others
    T.eq(bob('event_on ' .. OTHER .. ' push'), {'NOTICE bob :Event enabled'}, 'his events')
    T.eq(bob('set ' .. OTHER .. ' push_limit 3'), {'NOTICE bob :push_limit for ' .. OTHER .. ' is now 3'}, 'his limit')
    T.eq(bob('event_copy_from_to ' .. REPO .. ' ' .. OTHER), {'NOTICE bob :Copied the events of ' .. REPO
        .. ' to ' .. OTHER}, 'copied from another project to his')
    T.eq(bob('events ' .. REPO)[1]:match '^NOTICE bob :Events:' ~= nil, true, 'reads another project')
    T.eq(bob('event_on ' .. REPO .. ' issues:closed'), {'NOTICE bob :you do not manage ' .. REPO}, 'not others')
    T.eq(bob('set ' .. REPO .. ' push_limit 3'), {'NOTICE bob :you do not manage ' .. REPO}, 'nor their limits')
    T.eq(bob('event_copy_from_to ' .. OTHER .. ' ' .. REPO), {'NOTICE bob :you do not manage ' .. REPO},
        'nor copies to them')

    -- admin commands are refused to him, and not listed for him
    T.eq(bob('add_project x/y #y'), {'NOTICE bob :only admins may use add_project'}, 'no projects')
    T.eq(bob('set_credential hook other'), {'NOTICE bob :only admins may use set_credential'}, 'no credentials')
    T.eq(bob('add_manager ' .. REPO .. ' bob'), {'NOTICE bob :only admins may use add_manager'}, 'no managers')
    T.ok(not table.concat(bob 'help', ' '):find('add_project', 1, true), 'help lists only his commands')
    T.ok(table.concat(admin(c, 'help'), ' '):find('add_project', 1, true), "and an admin's")

    -- mutes: his name his project, and he sees only those
    T.eq(bob 'mute sender=x', {'NOTICE bob :name a project you manage'}, 'no mute on every project')
    T.eq(bob('mute project=' .. REPO .. ' sender=x'), {'NOTICE bob :you do not manage ' .. REPO}, 'nor on others')
    T.eq(admin(c, 'mute sender=x'), {'NOTICE alice :Added mute 1'}, 'an admin mutes everything')
    T.eq(bob('mute project=' .. OTHER .. ' sender=x'), {'NOTICE bob :Added mute 2'}, 'his project')
    T.eq(bob 'mutes', {'NOTICE bob :2: project=' .. OTHER .. ' sender=x'}, 'he sees his mute')
    T.eq(#admin(c, 'mutes'), 2, 'an admin sees both')
    T.eq(bob 'unmute 1', {'NOTICE bob :no such mute: 1'}, 'he cannot remove the global one')
    T.eq(bob 'unmute 2', {'NOTICE bob :Removed mute 2'}, 'but can his own')

    -- dropped, he is no one again
    T.eq(admin(c, 'drop_manager ' .. OTHER .. ' bob'), {'NOTICE alice :bob no longer manages ' .. OTHER}, 'dropped')
    T.eq(saved().projects[OTHER].managers, nil, 'no managers left')
    T.eq(bob 'projects', {}, 'ignored again')
    T.eq(admin(c, 'drop_manager ' .. OTHER .. ' bob'), {'NOTICE alice :bob does not manage ' .. OTHER}, 'twice')
end)

T.case('admins are added only in the client', function()
    local c = boot()
    c:take()
    T.eq(from(c, 'carol', 'projects'), {}, 'not yet an admin')
    command 'gh_add_admin carol'
    T.eq(saved().admins, {alice = true, carol = true}, 'saved')
    T.eq(from(c, 'carol', 'admins'), {'NOTICE carol :Admins: alice carol'}, 'an admin now')
    T.eq(from(c, 'carol', 'drop_admin alice'), {}, 'admins cannot remove admins')
    command 'gh_drop_admin carol'
    T.eq(from(c, 'carol', 'projects'), {}, 'no longer an admin')
end)

T.case('account names match in any case', function()
    local c = boot()
    c:take()
    T.eq(from(c, 'ALICE', 'admins'), {'NOTICE ALICE :Admins: alice'}, 'an admin, tagged in another case')
    command 'gh_add_admin Carol'
    T.eq(from(c, 'carol', 'admins'), {'NOTICE carol :Admins: Carol alice'}, 'added in one case, tagged in another')
    command 'gh_add_admin CAROL'
    T.eq(saved().admins, {alice = true, CAROL = true}, 'one entry, spelled as given last')
    command 'gh_drop_admin carol'
    T.eq(saved().admins, {alice = true}, 'dropped in any case')

    T.eq(admin(c, 'add_manager ' .. REPO .. ' Bob'), {'NOTICE alice :Bob manages ' .. REPO}, 'manager added')
    T.eq(from(c, 'BOB', 'set ' .. REPO .. ' push_limit 2'), {'NOTICE BOB :push_limit for ' .. REPO .. ' is now 2'},
        'manages in another case')
    T.eq(admin(c, 'add_manager ' .. REPO .. ' bob'), {'NOTICE alice :bob manages ' .. REPO}, 'added again')
    T.eq(saved().projects[REPO].managers, {bob = true}, 'still one entry')
    T.eq(admin(c, 'drop_manager ' .. REPO .. ' BOB'), {'NOTICE alice :BOB no longer manages ' .. REPO},
        'dropped in any case')
end)

T.case('channels no project uses are left; mutes go with their project', function()
    local c = boot()
    c:take()
    T.eq(admin(c, 'add_project a/b #new'), {'JOIN #new,#rutile', 'NOTICE alice :Added a/b'}, 'second project')
    T.eq(admin(c, 'set_channel a/b #Rutile'),
        {'JOIN #Rutile,#rutile', 'PART #new', 'NOTICE alice :a/b announces in #Rutile'},
        'moved: the old channel left')
    T.eq(admin(c, 'set_channel a/b #new'), {'JOIN #new,#rutile', 'NOTICE alice :a/b announces in #new'},
        'moved back: #rutile, in any case, still has a project')
    T.eq(admin(c, 'set_channel a/b bob'), {'NOTICE alice :not a channel: bob'}, 'a nick is no channel')
    T.eq(admin(c, 'add_project c/d @#new'), {'NOTICE alice :not a channel: @#new'}, 'nor a target with a prefix')
    T.eq(admin(c, 'projects'), {'NOTICE alice :Projects: ' .. REPO .. ' a/b'}, 'neither added')

    T.eq(admin(c, 'mute project=a/b sender=x'), {'NOTICE alice :Added mute 1'}, 'a mute on it')
    T.eq(admin(c, 'mute project=' .. REPO .. ' sender=x'), {'NOTICE alice :Added mute 2'}, 'one on the other')
    T.eq(admin(c, 'drop_project a/b'), {'PART #new', 'NOTICE alice :Removed a/b'}, 'dropped: its channel left')
    T.eq(saved().mutes, {[2] = {rule = {project = REPO, sender = 'x'}}}, 'its mute removed, the other kept')
end)

T.case('the manuals of client commands are right, and their examples run', function()
    boot()
    local checked, problems = 0, {}
    for name, cmd in pairs(HUB.current.commands) do
        if cmd.group == 'plugin github' and cmd.manual then
            for _, other in ipairs(cmd.manual.see or {}) do
                if not HUB.current.commands[other] or other == name then table.insert(problems, name .. ': ' .. other) end
            end
            for _, row in ipairs(cmd.manual.examples) do
                boot {[REPO] = {channel = '#rutile', authorized = {},
                    events = name == 'gh_event_off' and {push = true, ['issues:labeled'] = true} or {}}}
                local before = saved()
                if row[1]:match '^/(%S+)' ~= name then table.insert(problems, name .. ': ' .. row[1]) end
                command(row[1]:sub(2))
                for _, line in ipairs(T.log_lines 'error') do table.insert(problems, row[1] .. ': ' .. line) end
                -- what is on or off already is no error, and is not saved
                if pretty.write(saved()) == pretty.write(before) then table.insert(problems, row[1] .. ': nothing') end
                checked = checked + 1
            end
        end
    end
    T.ok(checked > 0, 'some were checked')
    T.eq(problems, {}, 'problems')
end)

T.case('client commands save, join and check events', function()
    local c = boot()
    c:take()
    -- registered in the order the plugin lists them, which /help keeps
    local names = {}
    for name, cmd in pairs(HUB.current.commands) do
        if cmd.group == 'plugin github' then table.insert(names, {cmd.order, name}) end
    end
    table.sort(names, function(x, y) return x[1] < y[1] end)
    for i, entry in ipairs(names) do names[i] = entry[2] end
    T.eq(names, {'gh_projects', 'gh_add_project', 'gh_set_channel', 'gh_drop_project',
        'gh_set_credential', 'gh_drop_credential', 'gh_authorize', 'gh_deauthorize',
        'gh_add_manager', 'gh_drop_manager', 'gh_managers', 'gh_add_admin', 'gh_drop_admin', 'gh_admins',
        'gh_events', 'gh_list_events', 'gh_event_on', 'gh_event_off', 'gh_event_copy_from_to',
        'gh_settings', 'gh_set', 'gh_mute', 'gh_unmute', 'gh_mutes',
        'gh_set_port'}, 'in order')
    T.eq(HUB.current.commands.gh_authorize.usage, 'repo authid', 'with usages')

    command 'gh_add_project a/b #new'
    T.eq(T.log_lines 'error', {}, 'added')
    T.ok(table.concat(c:take(), ' '):find('#new', 1, true), 'joined the new channel')
    T.eq(saved().projects['a/b'].channel, '#new', 'saved')

    command 'gh_event_on a/b pull_request:open'
    local logged = T.log_lines 'error'
    T.eq(logged[#logged], '/gh_event_on: unknown event: pull_request:open', 'misspelled event refused, in one line')
    T.eq(T.require 'hub.runtime.log'.errors().total, 0, 'a failure, not an error of the plugin')
    T.eq(saved().projects['a/b'].events, {}, 'not saved')

    command 'gh_event_on a/b pull_request:opened'
    T.ok(saved().projects['a/b'].events['pull_request:opened'], 'event on')
    local replies = T.log_lines 'github'
    T.eq(replies[#replies], 'Event enabled', 'replies go to the log')

    -- the private message commands run in the client too
    command 'gh_set a/b push_limit 4'
    T.eq(saved().projects['a/b'].push_limit, 4, 'push limit set from the client')
    command 'gh_mute project=a/b sender=bot'
    T.eq(saved().mutes[1].rule, {project = 'a/b', sender = 'bot'}, 'muted from the client')

    command 'gh_drop_credential gh'
    T.eq(saved().credentials.gh, nil, 'credential dropped')
    T.eq(saved().projects[REPO].authorized, {}, 'and its authorizations')
end)

T.case("Tab completes the client commands' repositories, accounts, events and mute criteria", function()
    local c = boot()
    c:take()
    command 'gh_add_project a/b #new'
    command 'gh_add_manager a/b Carol'
    command 'gh_mute project=a/b sender=bot'
    T.eq(T.log_lines 'error', {}, 'set up')

    T.eq(T.complete_args('gh_events ', ''), {'Libera-Chat/rutile', 'a/b'}, 'repositories, sorted')
    T.eq(T.complete_args('gh_events ', 'lib'), {REPO}, 'those starting with it, in any case')
    T.eq(T.complete_args('gh_events x ', ''), {}, 'nothing past the arguments')
    T.eq(T.complete_args('gh_add_project ', ''), {}, 'a new repository: none')
    T.eq(T.complete_args('gh_add_project a/c ', '#'), nil, 'a channel: the default')

    T.eq(T.complete_args('gh_authorize a/b ', ''), {'gh', 'other'}, 'authids')
    T.eq(T.complete_args('gh_deauthorize ' .. REPO .. ' ', ''), {'gh'}, 'those the project authorizes')
    T.eq(T.complete_args('gh_add_admin ', ''), {'Carol', 'alice'}, 'accounts the plugin knows')
    T.eq(T.complete_args('gh_drop_admin ', ''), {'alice'}, 'admins')
    T.eq(T.complete_args('gh_drop_manager a/b ', 'c'), {'Carol'}, "the project's managers")
    T.eq(T.complete_args('gh_drop_manager nope ', ''), {}, 'none for no project')

    T.eq(T.complete_args('gh_event_off ' .. REPO .. ' ', 'pull'), {'pull_request:opened', 'pull_request_review:submitted'},
        "the project's events")
    local on = T.complete_args('gh_event_on ' .. REPO .. ' ', 'pull_request:')
    T.ok(#on > 0, 'events to turn on')
    for _, event in ipairs(on) do
        T.ok(event ~= 'pull_request:opened', 'not one already on')
    end
    T.ok(T.complete_args('gh_list_events ', 'pull_request') [1] == 'pull_request', 'a name on its own, for its actions')

    T.eq(T.complete_args('gh_set a/b ', ''), {'ci', 'enabled', 'push_limit', 'show_repo'}, 'settings')
    T.eq(T.complete_args('gh_set a/b show_repo ', ''), {'on', 'off'}, "a setting's values")
    T.eq(T.complete_args('gh_set a/b push_limit ', ''), {}, 'none for a number')
    T.eq(T.complete_args('gh_set a/b nope ', ''), {}, 'nor for no setting')
    T.eq(T.complete_args('gh_mute ', 'p'), {'project=', 'pr='}, 'criteria')
    T.eq(T.complete_args('gh_mute sender=x ', 'project=a'), {'project=a/b'}, 'a value, after any criterion')
    T.eq(T.complete_args('gh_mute ', 'Project=L'), {'Project=' .. REPO}, 'the key as typed')
    T.eq(T.complete_args('gh_mute ', 'sender='), {}, 'no values for a sender')
    T.eq(T.complete_args('gh_unmute ', ''), {'1'}, 'mute ids')

    -- whether each argument names something there is, for the input line
    local function exists(name, ...)
        local words = {...}
        local cmd = HUB.current.commands['gh_' .. name]
        local t = {}
        for i, word in ipairs(words) do
            t[i] = cmd.exists({}, i, word, table.move(words, 1, i - 1, 1, {}))
        end
        return t
    end
    T.eq(exists('events', 'a/b'), {true}, 'a project')
    T.eq(exists('events', 'a/c'), {false}, 'no project')
    T.eq(exists('add_project', 'a/c', '#x'), {true, true}, 'a new project and a channel')
    T.eq(exists('add_project', 'a/c', 'bob'), {true, false}, 'a nick is no channel')
    T.eq(exists('authorize', REPO, 'nope'), {true, false}, 'no such authid')
    T.eq(exists('deauthorize', REPO, 'gh'), {true, true}, 'an authorized one')
    T.eq(exists('deauthorize', 'a/b', 'gh'), {true, false}, 'not for this project')
    T.eq(exists('drop_manager', 'a/b', 'CAROL'), {true, true}, 'a manager, in any case')
    T.eq(exists('drop_manager', REPO, 'carol'), {true, false}, 'not of this project')
    T.eq(exists('add_manager', 'a/b', 'anyone'), {true, true}, 'any account to add')
    T.eq(exists('set', 'a/b', 'show_repo', 'off'), {true, true, true}, 'a setting and its value')
    T.eq(exists('set', 'a/b', 'push_limit', '21'), {true, true, false}, 'a value out of bounds')
    T.eq(exists('set', 'a/b', 'nope', 'on'), {true, false, false}, 'no such setting')
    T.eq(exists('drop_admin', 'Alice'), {true}, 'an admin')
    T.eq(exists('drop_admin', 'bob'), {false}, 'not an admin')
    T.eq(exists('event_on', 'a/b', 'pull_request:opened'), {true, true}, 'an event')
    T.eq(exists('event_on', 'a/b', 'pull_request:open'), {true, false}, 'a misspelled one')
    T.eq(exists('event_off', REPO, 'push'), {true, true}, 'one on')
    T.eq(exists('unmute', '1'), {true}, 'a mute')
    T.eq(exists('unmute', '2'), {false}, 'no such mute')
end)

T.case('without saved data the plugin starts from defaults, and saves only on a change', function()
    local c, listener = boot(nil, {data = false})
    c:take()
    T.eq(listener.port, 8000, 'the default port')
    T.ok(not path.exists(dat), 'nothing saved by starting')
    command 'gh_add_admin alice'
    T.eq(saved(), {port = 8000, projects = {}, credentials = {}, admins = {alice = true},
        mutes = {}, next_mute = 1}, 'the defaults saved with the change')
end)

T.case('saved data lacking keys takes their defaults and keeps the rest', function()
    local c, listener = boot(nil, {data = {port = 8124, admins = {alice = true}}})
    c:take()
    T.eq(listener.port, 8124, 'the saved port')
    T.eq(saved(), {port = 8124, admins = {alice = true}}, 'the file left alone')
    T.eq(from(c, 'alice', 'projects'), {'NOTICE alice Projects:'}, 'no projects by default')
    T.eq(from(c, 'alice', 'mute sender=x'), {'NOTICE alice :Added mute 1'}, 'mutes numbered from 1')
end)

T.case('saved data survives a restart', function()
    local c = boot()
    c:take()
    admin(c, 'set ' .. REPO .. ' push_limit 3')
    local real = snowcone.start_httpd
    snowcone.start_httpd = function() return {close = function() end} end
    T.boot {config = {
        plugins = {directory = dir, modules = {'github'}, custom = {github = {network = 'libera'}}},
        networks = {},
    }}
    snowcone.start_httpd = real
    T.eq(saved().projects[REPO].push_limit, 3, 'kept')
end)

T.case('the view draws, scrubbing what came over IRC', function()
    boot()
    T.command 'gh_add_project Libera-Chat/x\x03 #a\x02b'
    T.command('gh_set ' .. REPO .. ' enabled off')
    local control = T.require 'hub.ui.control'
    control.set_view 'github'
    HUB.current.routes['ui.draw']()
    T.eq(T.log_lines 'error', {}, 'no errors')
    local shown, off = false, false
    for _, win in ipairs(fake_ncurses.windows) do
        for y = 0, win.y or 0 do
            local row = fake_ncurses.row(win, y)
            T.ok(not row:find '[\x00-\x1f]', 'no control characters: ' .. row)
            if row:find('Libera-Chat/x\u{2403}', 1, true) and row:find('#a\u{2402}b', 1, true) then shown = true end
            if row:find('off ' .. REPO, 1, true) then off = true end
        end
    end
    T.ok(shown, 'shown as symbols')
    T.ok(off, 'a disabled project marked')

    -- the filter matches a project's name, channel or managers
    local function drawn(text)
        HUB.current.routes['ui.draw']()
        for y = 0, tty_height - 2 do
            local cells = {}
            for x = 0, tty_width - 1 do
                local cell = (fake_ncurses.screen[y] or {})[x]
                cells[x + 1] = cell and cell[1] or ' '
            end
            if table.concat(cells):find(text, 1, true) then return true end
        end
        return false
    end
    T.ok(drawn(REPO) and drawn 'Libera-Chat/x', 'both')
    T.command 'filter chat/x'
    T.ok(drawn 'Libera-Chat/x' and not drawn(REPO), 'only the one that matches')
end)

T.case("a request whose handler fails is the plugin's error, and gets a 500; so does a listener that can't start, not a client's failed connection", function()
    local _, listener = boot()
    T.eq(deliver(listener, 'push', '{not json'), nil, 'no status: the host answers 500')
    local errors = T.log_lines 'error'
    T.eq(#errors, 1, 'one error')
    T.ok(errors[1]:find('^plugin github httpd: '), errors[1])

    listener.cb(nil, 'bind', 'address in use')
    errors = T.log_lines 'error'
    T.eq(errors[2], 'plugin github httpd: http bind: address in use', 'a listener that failed')

    -- a client's failed connection is only logged
    for _, what in ipairs {'read', 'write', 'accept'} do listener.cb(nil, what, 'connection reset') end
    T.eq(#T.log_lines 'error', 2, 'no errors for clients')
    local lines = T.log_lines 'github'
    T.eq({lines[#lines - 2], lines[#lines]}, {'http read: connection reset', 'http accept: connection reset'}, 'logged')
end)

-- a case of its own: T.run returns at the first sleep, before later cases
T.case('commands save while disconnected, and a network that does not exist stops the plugin', function()
    local c = boot()
    c:take()
    c:finish 'reset by peer'
    command 'gh_add_project a/b #new'
    T.eq(T.log_lines 'error', {}, 'no failure while disconnected')
    T.eq(saved().projects['a/b'].channel, '#new', 'saved, to be joined on registering')
    T.eq(c:take(), {}, 'nothing sent')

    boot(nil, {network = 'nope'})
    local failed, failure
    for _, entry in ipairs(T.require 'hub.features.plugins'.loaded) do
        if entry.name == 'github' then failed, failure = entry.error, entry.failure end
    end
    T.eq(failed, 'plugins.custom.github.network: no network nope', 'stopped, naming the setting')
    T.eq(failure, true, "a failure, the user's to fix")
end)

T.case('remove the plugin directory', function()
    for _, name in ipairs {'github.lua', 'github.events.txt', 'github.dat'} do
        os.remove(path.join(dir, name))
    end
    T.ok(os.remove(dir), 'removed')
end)

T.run()
