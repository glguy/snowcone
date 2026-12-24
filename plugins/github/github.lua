-- Snowcone Plugin for Processing GitHub Events into IRC Notifications
--
-- This plugin processes GitHub webhook events and formats them into IRC notifications.
-- For more information on GitHub webhook events and payloads, visit:
-- https://docs.github.com/en/webhooks/webhook-events-and-payloads
--
-- A snowcone hub plugin. In the hub configuration:
--
--   [plugins]
--   modules = ['github']
--
--   [plugins.custom.github]
--   network = 'libera'   # where to announce and take commands
--
-- Projects and their managers, admins, credentials, mutes and the port
-- are saved in github.dat beside the plugin; github.events.txt there
-- lists the valid event names.
--
-- Author: Eric Mertens (glguy@libera.chat)
-- License: ISC
-- Copyright © 2024 Eric Mertens

--- @alias headers table<string, string>
--- @alias replacement (table<string, replacement>|string|number)

--#region IMPORTS

local dir = require 'pl.dir'
local file = require 'pl.file'
local path = require 'pl.path'
local sha256 = myopenssl.get_digest 'sha256'
local tablex = require 'pl.tablex'

--- Decode a JSON text: null is nil, so an absent field and a null one are
--- the same, and a bad text raises an error. By luajson ('json') where it is
--- installed, else dkjson, which is the one Debian has for Lua 5.4.
--- @type fun(text: string): any
local decode_json
do
    local found, json = pcall(require, 'json')
    if found then
        -- its default gives a sentinel for null, which is truthy
        decode_json = function(text) return json.decode(text, json.decode.simple) end
    else
        local dkjson = require 'dkjson'
        decode_json = function(text)
            -- nil for null, and no metatables
            local value, _, err = dkjson.decode(text, 1, nil, nil, nil)
            if err then error(err, 0) end
            return value
        end
    end
end

local repo_url = 'https://github.com/Libera-Chat/rutile'

local scrub_repls = {}
for i = 0, 0x1f do scrub_repls[string.char(i)] = utf8.char(0x2400 + i) end
scrub_repls['\x0a'] = '␤'
scrub_repls['\x7f'] = '␡'

--- Make control characters visible, so they can't format or break a line
--- @param str string
--- @return string
local function scrub(str)
    return (str:gsub('[\x00-\x1f\x7f]', scrub_repls))
end

--- Split a line into words separated by spaces
--- @param str string
--- @return string[]
local function split(str)
    local words = {}
    for word in str:gmatch '[^ ]+' do table.insert(words, word) end
    return words
end

--- Set when the plugin starts: the plugin api, the network to announce
--- on, the saved configuration and the set of valid event names
local api, net, config, all_events

--- Save the configuration so it survives restarts
local function save()
    api.save(config)
end

--- A new configuration with nothing set. A saved one lacking a key takes
--- its value from here.
--- @return table
local function default_config()
    return {
        debug = false,
        port = 8000,
        projects = {},
        credentials = {},
        admins = {},
        mutes = {},
        next_mute = 1,
    }
end

--- Send a command to the configured network
local function send(command, ...)
    return api.send(net, command, ...)
end

--#endregion
--#region PROJECT SETTINGS

--- A setting each project has a value of, saved in the project under the
--- setting's name once it is set. Adding one here is all it takes for the
--- settings and set commands, and Tab, to know it.
--- @class github.Setting
--- @field help string
--- @field default any
--- @field parse fun(word: string): any the value a word names, or nil
--- @field show fun(value: any): string the word for a value
--- @field expects string the words parse takes, for an error
--- @field words string[] Tab's candidates

--- A setting that is on or off
--- @param default boolean
--- @param help string
--- @return github.Setting
local function switch(default, help)
    return {
        help = help, default = default, expects = 'on or off', words = {'on', 'off'},
        parse = function(word)
            if word == 'on' then return true end
            if word == 'off' then return false end
        end,
        show = function(value) return value and 'on' or 'off' end,
    }
end

--- A setting that is a whole number from low to high
--- @param default integer
--- @param low integer
--- @param high integer
--- @param help string
--- @return github.Setting
local function whole_number(default, low, high, help)
    return {
        help = help, default = default, expects = low .. ' to ' .. high, words = {},
        parse = function(word)
            local n = word:match '^%d+$' and math.tointeger(tonumber(word))
            if n and low <= n and n <= high then return n end
        end,
        show = tostring,
    }
end

--- A setting that is one of some words
--- @param default string
--- @param words string[]
--- @param help string
--- @return github.Setting
local function choice(default, words, help)
    return {
        help = help, default = default, words = words,
        expects = table.concat(words, ', ', 1, #words - 1) .. ' or ' .. words[#words],
        parse = function(word)
            for _, candidate in ipairs(words) do
                if word == candidate then return word end
            end
        end,
        show = tostring,
    }
end

--- @type table<string, github.Setting>
local settings = {
    ci = choice('all', {'all', 'failures'}, 'Which check suites and workflow runs to announce'),
    enabled = switch(true, 'Announce the project; off keeps its events and settings for later'),
    push_limit = whole_number(1, 1, 20, 'How many lines one push may announce'),
    show_repo = switch(true, "Start announcements with the repository's name"),
}

--- A project's value of a setting: the one set, or the default
--- @param project table
--- @param name string
--- @return any
local function get_setting(project, name)
    local value = project[name]
    if value == nil then return settings[name].default end
    return value
end

--#endregion
--#region MESSAGE FORMATTING
-- a table with each of names as a key, for asking whether one is there
local function Set(names)
    local set = {}
    for _, name in ipairs(names) do set[name] = true end
    return set
end

--- Generates a hexadecimal representation of a hash from a given string.
--- @param bytes string The input string to be hashed.
--- @return string
local function hexbytes(bytes)
    local hex_representation = {}
    for i = 1, #bytes do
        hex_representation[i] = string.format('%02x', bytes:byte(i))
    end
    return table.concat(hex_representation)
end

--- Ensure that a string isn't longer than a given limit, truncate if needed
--- @param str string String to truncate
--- @param limit integer Maximum length in bytes of the kept text
--- @return string
local function truncate(str, limit)
    if #str > limit then
        -- cut before the UTF-8 character that byte `limit` belongs to
        local cut = limit
        while cut > 1 and str:byte(cut) & 0xC0 == 0x80 do
            cut = cut - 1
        end
        return str:sub(1, cut - 1) .. '…'
    else
        return str
    end
end

local function pretty_seconds(x)
    x = math.ceil(x / 60)

    if x <= 0 then return 'now' end
    local result = x%60 .. 'm'
    x = x // 60

    if x == 0 then return result end
    result = x%24 .. 'h' .. result
    x = x // 24

    if x == 0 then return result end
    return x .. 'd' .. result
end

--- IRC colours of actions: forward progress or completion in blue,
--- starting something in green, ending it in red, reopening it in
--- purple, and what calls for attention in yellow; with _ as spaces
local action_colors = {
    merged = '02', assigned = '02', resolved = '02', pushed = '02', approved = '02',
    created = '03', opened = '03', commented = '03', reviewed = '03',
    deleted = '04', closed = '04', removed = '04',
    reopened = '06',
    ['force pushed'] = '08', ['requested changes'] = '08',
}

--- IRC colours of a check suite's or workflow run's conclusions, with _
--- as spaces
local conclusion_colors = {
    success = '03',
    failure = '04',
    ['timed out'] = '04',
    ['startup failure'] = '04',
}

--- Render a name from the GitHub API, such as an action, in bold,
--- with _ as spaces, in its colour if it has one
--- @param name string
--- @param colors table<string, string> colours by name
--- @return string text IRC-formatted, human-readable text
local function format_name(name, colors)
    name = scrub((name:gsub('_', ' ')))
    local color = colors[name]
    return '\x02' .. (color and '\x03' .. color or '') .. name .. '\x0f'
end

--- Render an action, such as opened or force_pushed
--- @param action string
--- @return string
local function format_action(action)
    return format_name(action, action_colors)
end

--- Render a check suite's or workflow run's conclusion
--- @param conclusion string
--- @return string
local function format_conclusion(conclusion)
    return format_name(conclusion, conclusion_colors)
end

--- Render a truncated commit ID
--- @param str string
--- @return string
local function format_commit_id(str)
    return '\x1d' .. str:sub(1,9) .. '\x0f'
end

--- Given a replacement and an interpolation string evaluate all of the
--- interpolation placeholders.
---
--- Placeholders format: '{' '#'? ('.' <field name>)* '}'
--- Leading '#' uses raw replacement, otherwise control characters are replaced.
--- Each '.' <field name> causes the replacement value to be indexed.
--- Final replacement values are converted to string and truncated.
---
--- @param obj replacement Replacements
--- @param str string Format string
--- @return string
local function interpolate(obj, str)
    return (str:gsub('{(#?%.[._%a]*)}', function(expr)
        local cursor, raw, rest = obj, expr:match '^(#?)(.*)$'
        while rest ~= '' do
            local key
            key, rest = rest:match '^%.([_%a]*)(.*)$'
            cursor = cursor[key]
            if cursor == nil then
                error ('bad interpolation {' .. expr .. '} in: ' .. str)
            end
        end
        cursor = tostring(cursor)
        if raw == '' then
            -- trim and consolidate whitespace, truncate, scrub controls
            return scrub(truncate(cursor:gsub('%s+', ' '):match('^ ?(.-) ?$'), 100))
        end
        return cursor
    end))
end

local function match_rule(rule, event, body)
    for name, value in pairs(rule) do
        local thing
        if 'project' == name then
            thing = body.repository and body.repository.full_name
                 or body.organization and body.organization.login
        elseif 'sender' == name then
            thing = body.sender and body.sender.login
        elseif 'event' == name then
            -- an event's name alone stands for each of its actions
            thing = event:match '^[^:]*' == value and value or event
        elseif 'pr' == name then
            -- comments on a PR's conversation arrive as issue_comment
            thing = body.pull_request and body.pull_request.number
                 or body.issue and body.issue.pull_request and body.issue.number
        elseif 'issue' == name then
            thing = body.issue and body.issue.number
        end
        if thing ~= value then return false end
    end
    return true
end

--- Drop the mutes whose time is up
local function prune_mutes()
    local now = os.time()
    local pruned = false
    for mute_id, mute in pairs(config.mutes) do
        if mute.expire and mute.expire <= now then
            config.mutes[mute_id] = nil
            api.log('Mute %d expired', mute_id)
            pruned = true
        end
    end
    if pruned then save() end
end

--- The branch a check suite or workflow run ran for, as owner:branch when
--- it is a fork's; nil when GitHub doesn't say whose it is
--- @param body table event payload
--- @param run table its check_suite or workflow_run
--- @return string?
local function run_branch(body, run)
    local head = run.head_repository
    -- only workflow runs have one, but for a fork that was deleted
    if body.workflow_run and not head then return end
    if run.head_branch and head and head.full_name ~= body.repository.full_name then
        return head.owner.login .. ':' .. run.head_branch
    end
    return run.head_branch
end

--- Set x_target, x_commit_id and x_action for a check suite or workflow
--- run: the PR or branch it ran for, its commit, and its state
--- @param body table event payload
--- @param run table its check_suite or workflow_run
local function describe_run(body, run)
    local top_pr = run.pull_requests[1]
    local branch = run_branch(body, run)
    body.x_commit_id = format_commit_id(run.head_sha)
    if top_pr then
        body.x_target = interpolate(top_pr, "PR #{#.number}")
    elseif branch then
        body.x_target = '\x0302' .. interpolate({branch = branch}, '{.branch}') .. '\x0f'
    else
        body.x_target = 'commit'
    end

    if body.action == 'completed' then
        body.x_action = format_conclusion(run.conclusion)
    else
        body.x_action = format_action(body.action)
    end
end

--- What an announcement starts with, unless the project's show_repo is off
local repo_prefix = '[{.repository.owner.login}/\x02{.repository.name}\x02] '

-- do_notify sets x_prefix, to repo_prefix or nothing
local common_prefix = '{#.x_prefix}'
local action_prefix = common_prefix .. '\x02{.sender.login}\x02 {#.x_action} '

--- A commit's summary: the first line of its message
--- @param commit table
--- @return string
local function commit_summary(commit)
    return commit.message:match '^%s*([^\r\n]*)'
end

--- Who wrote a pushed commit, when that isn't who pushed it
--- @param body table push event payload
--- @param commit table
--- @return string
local function commit_credit(body, commit)
    -- the username is absent when GitHub knows no account for the email
    local author = commit.author.username or commit.author.name
    if author:lower() == body.sender.login:lower() then return '' end
    return interpolate({author = author}, ' (by {.author})')
end

--- The part of a comment or review worth quoting: without the lines it
--- quotes from others or its HTML comments, which GitHub doesn't show.
--- All of it, when that leaves nothing.
--- @param text string
--- @return string
local function excerpt(text)
    -- found by hand: a pattern for a whole comment would search to the end
    -- of the text again for every one left open
    local parts, pos = {}, 1
    while true do
        local open = text:find('<!--', pos, true)
        local close = open and text:find('-->', open + 4, true)
        if not close then break end
        table.insert(parts, text:sub(pos, open - 1))
        pos = close + 3
    end
    table.insert(parts, text:sub(pos))

    local lines = {}
    for line in table.concat(parts):gmatch '[^\r\n]+' do
        if not line:match '^%s*>' then table.insert(lines, line) end
    end
    local kept = table.concat(lines, '\n')
    return kept:find '%S' and kept or text
end

--- How to word an action on an issue or PR that its name alone doesn't
--- explain: the action to show, and format strings to put before and
--- after the issue or PR. With a detail, they can use it as x_detail; an
--- event lacking it is worded by its action's name.
--- @class github.Wording
--- @field action string
--- @field before string?
--- @field after string?
--- @field detail (fun(body: table): string?)?

local function label_name(body) return body.label and body.label.name end
local function assignee_name(body) return body.assignee and body.assignee.login end
local function milestone_name(body) return body.milestone and body.milestone.title end
local function reviewer_name(body)
    return body.requested_reviewer and body.requested_reviewer.login
        or body.requested_team and body.requested_team.name
end

--- @type table<string, github.Wording>
local wordings = {
    labeled = {action = 'labeled', after = ' as \x02{.x_detail}\x02', detail = label_name},
    unlabeled = {action = 'removed', before = 'label \x02{.x_detail}\x02 from ', detail = label_name},
    assigned = {action = 'assigned', after = ' to \x02{.x_detail}\x02', detail = assignee_name},
    unassigned = {action = 'unassigned', before = '\x02{.x_detail}\x02 from ', detail = assignee_name},
    milestoned = {action = 'added', after = ' to milestone \x02{.x_detail}\x02', detail = milestone_name},
    demilestoned = {action = 'removed', after = ' from milestone \x02{.x_detail}\x02', detail = milestone_name},
    review_requested = {
        action = 'requested review', before = 'from \x02{.x_detail}\x02 on ', detail = reviewer_name,
    },
    review_request_removed = {
        action = 'removed', before = 'review request for \x02{.x_detail}\x02 on ', detail = reviewer_name,
    },
    synchronize = {action = 'pushed', before = 'to '},
    ready_for_review = {action = 'marked', after = ' ready for review'},
    converted_to_draft = {action = 'converted', after = ' to draft'},
}

--- Word the event's action on an issue or PR, setting x_action and x_detail
--- @param body table event payload
--- @param subject string the issue or PR, as a format string
--- @return string format who did what to it
local function describe_action(body, subject)
    local wording = wordings[body.action]
    if wording and wording.detail then
        body.x_detail = wording.detail(body)
        if not body.x_detail then wording = nil end
    end
    if not wording then wording = {action = body.action} end
    body.x_action = format_action(wording.action)
    return action_prefix .. (wording.before or '') .. subject .. (wording.after or '')
end

--- How to word a submitted review, by its state: the action, and what
--- goes between it and the PR
local review_wordings = {
    approved = {'approved', ''},
    changes_requested = {'requested changes', 'on '},
    commented = {'reviewed', ''},
}

--- Announce a comment, created or otherwise changed
--- @param body table event payload, with a comment
--- @param on string what the comment is on, as a format string
--- @return string[]
local function comment_messages(body, on)
    local what
    if body.action == 'created' then
        body.x_action = format_action('commented')
        what = 'on '
    else
        body.x_action = format_action(body.action)
        what = 'comment on '
    end
    body.x_excerpt = excerpt(body.comment.body)
    return {interpolate(body,
        action_prefix .. what .. on .. ': {.x_excerpt} - \x0308{#.comment.html_url}')}
end

--- The conclusions that mean failing. The others, such as cancelled and
--- skipped, don't.
local failing_conclusions = Set{'failure', 'timed_out', 'startup_failure'}

--- Announce a check suite or workflow run, if the project's ci setting
--- calls for it
--- @param body table event payload
--- @param project table
--- @param run table its check_suite or workflow_run
--- @param name string its name, as a format string
--- @param link string what ends the announcement, as a format string
--- @return string[]?
local function run_messages(body, project, run, name, link)
    if get_setting(project, 'ci') == 'failures'
        and not (body.action == 'completed' and failing_conclusions[run.conclusion]) then return end
    describe_run(body, run)
    return {interpolate(body, common_prefix .. name .. ' for {#.x_target} {#.x_commit_id}: {#.x_action}' .. link)}
end

--- Functions for generating an announcement message for each supported event type
--- @type table<string, fun(body: table, project: table): string[]?>
local formatters = {
    push = function(body)
        if not body.head_commit then
            return
        end

        local target = body.ref:match('^refs/heads/(.*)$')
        if not target then
            target = body.ref:match('^refs/tags/(.*)$')
            if not target then
                return
            end
            target = 'tag ' .. target
        end

        local n = #body.commits
        -- a tag, or a new branch at an existing commit, brings no commits
        body.x_n = n == 0 and '' or n == 1 and '1 commit to ' or n .. ' commits to '
        body.x_target = target
        body.x_after = format_commit_id(body.after)
        body.x_action = format_action(body.forced and 'force pushed' or 'pushed')
        body.x_summary = commit_summary(n > 0 and body.commits[n] or body.head_commit)
        body.x_credit = n > 0 and commit_credit(body, body.commits[n]) or ''
        -- a force push also drops commits, which only the comparison shows
        body.x_url = n == 1 and not body.forced and body.commits[1].url or body.compare

        local messages = {interpolate(body,
            action_prefix .. '{#.x_n}\x0302{.x_target}\x0f {#.x_after}: {.x_summary}{#.x_credit} - \x0308{#.x_url}')}
        for i = n-1, 1, -1 do
            local repl = {
                x_id = format_commit_id(body.commits[i].id),
                x_summary = commit_summary(body.commits[i]),
                x_credit = commit_credit(body, body.commits[i]),
            }
            table.insert(messages, interpolate(repl, '... {#.x_id}: {.x_summary}{#.x_credit}'))
        end
        return messages
    end,

    issue_comment = function(body)
        body.x_kind = body.issue.pull_request and 'PR' or 'issue' -- PRs are a special kind of issue.
        return comment_messages(body, '{#.x_kind} #{#.issue.number} ({.issue.title})')
    end,

    commit_comment = function(body)
        body.x_commit_id = format_commit_id(body.comment.commit_id)
        return comment_messages(body, 'commit {#.x_commit_id}')
    end,

    pull_request_review_comment = function(body)
        return comment_messages(body, 'PR #{#.pull_request.number} ({.pull_request.title})')
    end,

    issues = function(body)
        local what = describe_action(body, 'issue #{#.issue.number}')
        local reason = body.action == 'closed' and body.issue.state_reason
        if reason == 'completed' then
            body.x_action = format_action('resolved')
        elseif reason then
            body.x_reason = reason:gsub('_', ' ')
            what = what .. ' as {.x_reason}'
        end
        return {interpolate(body, what .. ': \x02{.issue.title}\x02 - \x0308{#.issue.html_url}')}
    end,

    pull_request_review = function(body)
        local wording = body.action == 'submitted' and review_wordings[body.review.state]
            or {body.action, 'review on '}
        body.x_action = format_action(wording[1])
        body.x_excerpt = body.review.body and excerpt(body.review.body)
        return {interpolate(body,
            action_prefix .. wording[2] .. 'PR #{#.pull_request.number} \z
            ({.pull_request.title})' .. (body.x_excerpt and ': {.x_excerpt}' or '') .. ' \z
            - \x0308{#.review.html_url}')}
    end,

    pull_request = function(body)
        local opened = body.action == 'opened'
        local draft = opened and body.pull_request.draft
        local what = describe_action(body, (draft and 'draft ' or '') .. 'PR #{#.pull_request.number}')
        if body.action == 'closed' and body.pull_request.merged then
            body.x_action = format_action('merged')
        end
        local size = opened and ' (+{#.pull_request.additions} -{#.pull_request.deletions} \z
            into \x0302{.pull_request.base.ref}\x0f)' or ''
        return {interpolate(body,
            what .. ': {.pull_request.title}' .. size .. ' - \x0308{#.pull_request.html_url}')}
    end,

    check_suite = function(body, project)
        return run_messages(body, project, body.check_suite,
            'Check suite \x02{.check_suite.app.name}\x02', '')
    end,

    workflow_run = function(body, project)
        return run_messages(body, project, body.workflow_run,
            'Workflow \x02{.workflow_run.name}\x02', ' - \x0308{#.workflow_run.html_url}')
    end,

    -- Special event for r10k deployments
    deploy = function(body)
        local _, count = body.environment:gsub("%S+", "")
        body.x_count = count > 1 and (count .. " environments") or "1 environment"
        return {interpolate(body,
            common_prefix .. '{#.x_count} \x02\x0302deployed\x0f: \x02{.environment}\x02')}
    end,
}

--#endregion
--#region FILESYSTEM HELPERS

--- Compute the application's cache directory respecting XDG conventions
--- @return string path cache directory path
local function cache_dir()
    local xdg_cache_home = os.getenv 'XDG_CACHE_HOME'
    if xdg_cache_home ~= nil and xdg_cache_home ~= '' then
        return path.join(xdg_cache_home, 'snowcone')
    end
    local home = assert(os.getenv 'HOME')
    return path.join(home, '.cache', 'snowcone')
end

--- The start of the names of the request bodies saved for an event
--- @param event string as GitHub names it, without an action
--- @return string
local function saved_prefix(event)
    return 'gh-notify-' .. event .. '-'
end

--- The name a request body is saved under, in the cache directory
--- @param event string
--- @param delivery string GitHub's id of the delivery
--- @return string
local function saved_name(event, delivery)
    return saved_prefix(event) .. delivery .. '.json'
end

--#endregion
--#region HTTP LOGIC
--#region HTTP REPLIES

local plain_text_headers = {['Content-Type'] = 'text/plain'}

local function reply_ok(body)
    return 200, body, plain_text_headers
end

local function reply_no_content()
    return 204, '', plain_text_headers
end

local function reply_found(location)
    return 302, 'document at ' .. location, {Location = location, ["Content-Type"] = "text/plain"}
end

local function reply_bad_request()
    return 400, 'bad request', plain_text_headers
end

local function reply_unauthorized()
    return 401, 'unauthorized', plain_text_headers
end

local function reply_forbidden()
    return 403, 'forbidden', plain_text_headers
end

local function reply_not_found()
    return 404, 'not found', plain_text_headers
end

local function reply_method_not_allowed()
    return 405, 'method not allowed', plain_text_headers
end

--#endregion

--- Process a raw JSON body as a GitHub notification.
--- @param authid string? Authentication identifier or nil to bypass check
--- @param delivery string? UUID for event
--- @param event string Event name
--- @param raw_body string JSON encoded object
--- @return number status HTTP response status code
--- @return string body HTTP response body
--- @return headers headers HTTP response headers
local function do_notify(authid, delivery, event, raw_body)
    local body = decode_json(raw_body)
    local full_name = body.repository and body.repository.full_name
                   or body.organization and body.organization.login
    if not full_name then
        api.log('Ignoring %s: no repository or organization', event)
        return reply_no_content()
    end
    local project = config.projects[full_name]

    if authid and project and not project.authorized[authid] then
        return reply_forbidden()
    end

    -- Save body for debugging and replay, but delay saving the event until we've checked it's valid
    if config.debug and delivery then
        local filename = path.join(cache_dir(), saved_name(event, delivery))
        local ok, err = file.write(filename, raw_body)
        if not ok then
            api.log('Saving %s failed: %s', filename, err)
        end
    end

    -- <event> or <event>:<action>
    local full_event = event
    if body.action then
        full_event = full_event .. ':' .. body.action
    end

    -- If a message is called for, store it here
    local messages
    if project and get_setting(project, 'enabled') and project.events[full_event] then
        local formatter = formatters[event]
        if not formatter then
            api.log('Error: No formatter for enabled event: %s', event)
            return reply_no_content()
        end

        prune_mutes()
        for mute_id, mute in pairs(config.mutes) do
            if match_rule(mute.rule, full_event, body) then
                api.log('Skipping %s %s due to mute %d', full_name, full_event, mute_id)
                return reply_no_content()
            end
        end

        body.x_prefix = get_setting(project, 'show_repo') and interpolate(body, repo_prefix) or ''
        messages = formatter(body, project)
    end

    if messages then
        local n = math.min(get_setting(project, 'push_limit'), #messages)
        for i = 1, n do
            local ok, err = api.try(send, 'NOTICE', project.channel, messages[i])
            if not ok then
                api.log('Announcement to %s failed: %s', project.channel, err)
                break
            end
        end
        api.log('Announcing %s %s %s', full_name, full_event, project.channel)
    else
        api.log('Ignoring %s %s', full_name, full_event)
    end
    return reply_no_content()
end

--- Map of target patterns to response handler functions.
--- Each handler expects: HTTP headers, HTTP method, HTTP body, pattern matches...
--- @type table<string, fun(headers: headers, method: string, body: string, ...: string): number, string, headers>
local routes = {
    ['^/notify/(.*)$'] = function(headers, method, body, notify_name)
        if method ~= 'POST' then
            return reply_method_not_allowed()
        end

        local event = headers['x-github-event']
        local delivery = headers['x-github-delivery']
        local signature = headers['x-hub-signature-256']

        if not delivery then
            delivery = hexbytes(sha256:digest(body))
        end

        if not (event and signature) then
            return reply_bad_request()
        end

        -- The signature covers only the body, and these name the debug file
        if not (event:match '^[%w_]+$' and delivery:match '^[%w-]+$') then
            return reply_bad_request()
        end

        local secret = config.credentials[notify_name]
        local expected = secret and 'sha256=' .. hexbytes(sha256:hmac(body, secret))
        if not (expected and myopenssl.constant_time_equal(signature, expected)) then
            return reply_unauthorized()
        end

        return do_notify(notify_name, delivery, event, body)
    end,

    ['^/$'] = function(_, method)
        if method ~= 'GET' then
            return reply_method_not_allowed()
        end
        return reply_found(repo_url)
    end,

    ['^/robots.txt$'] = function(_, method)
        if method ~= 'GET' then
            return reply_method_not_allowed()
        end
        return reply_ok('User-agent: *\nDisallow: /\n')
    end,
}

--- The httpd failures that mean the listener didn't start
local listener_failures = Set{'resolve', 'open', 'set_option', 'bind', 'listen'}

--- Callback logic for an httpd event. A handler's error goes to the
--- host, which answers 500 and reports it as the plugin's, with its
--- traceback; so does a listener that couldn't start. A connection that
--- failed (read, write, accept: a client that reset, sent a bad request
--- or timed out) is the client's doing, and only logged.
--- @param method? string HTTP request method or nil
--- @param target string HTTP request path or error kind
--- @param body string HTTP request body or error message
--- @param headers? headers HTTP request headers or nil
--- @return number? status HTTP reponse status
--- @return string? body HTTP response bode
--- @return headers? headers HTTP response headers
local function on_http(method, target, body, headers)

    -- No method means target:error_kind body:error_message
    if method == nil then
        if listener_failures[target] then
            error(string.format('http %s: %s', target, body), 0)
        end
        api.log('http %s: %s', target, body)
        return
    end

    for pattern, handler in pairs(routes) do
        local matches = {target:match(pattern)}
        if next(matches) then
            return handler(headers or {}, method, body, table.unpack(matches))
        end
    end

    return reply_not_found()
end

--#endregion
--#region COMMANDS

--- Break up the keys of a table into multiple lines trying to keep them under 400 characters long
--- @param tab table Table whose keys are enumerated
--- @param prefix string? Prefix to add to first line of output
--- @param sep string? Element separator defaulting to space
--- @return string[] lines
local function keys_as_lines(tab, prefix, sep)
    local lines = {}
    local acc = {}
    local n = 0 -- length of acc joined with separators

    if prefix then
        table.insert(acc, prefix)
        n = #prefix
    end

    for name in tablex.sort(tab) do
        if next(acc) and n + 1 + #name > 400 then
            table.insert(lines, table.concat(acc, sep or ' '))
            acc = {}
            n = 0
        end

        if next(acc) then n = n + 1 end
        table.insert(acc, name)
        n = n + #name
    end

    if next(acc) then
        table.insert(lines, table.concat(acc, sep or ' '))
    end

    return lines
end

--- The name in a set of accounts that matches name: the same with IRC's
--- rfc1459 casemapping, as services compare account names, whatever the
--- network's casemapping
--- @param set table<string, any>
--- @param name string
--- @return string?
local function find_name(set, name)
    local key = snowcone.irccase(name)
    for candidate in pairs(set) do
        if snowcone.irccase(candidate) == key then return candidate end
    end
end

--- Issue a JOIN command for the channels we need to be able to announce in.
--- The server ignores a JOIN for a channel we're already in.
local function join_channels()
    local channels = {}
    for _, project in pairs(config.projects) do
        channels[project.channel] = true
    end

    for _, line in ipairs(keys_as_lines(channels, nil, ',')) do
        send('JOIN', line)
    end
end

--- Join the channels now when registered. Not being registered is no
--- matter: registering joins them (net.registered).
local function join_if_registered()
    if api.net(net).registered then join_channels() end
end

--- Leave a channel that no project announces in any more, compared by the
--- network's casemapping. Not being connected is no matter: registering
--- joins only the channels in use.
--- @param channel string
local function part_if_unused(channel)
    local key = api.fold(net, channel)
    for _, project in pairs(config.projects) do
        if api.fold(net, project.channel) == key then return end
    end
    api.try(send, 'PART', channel)
end

--- Why an event name can't be announced, or nil when it can
--- @param event string # <event> or <event>:<action>
--- @return string?
local function event_problem(event)
    -- Check that the event is in the GitHub API
    if not all_events[event] then
        return 'unknown event: ' .. event
    end

    -- Check if we have a formatter for this event
    local prefix = event:match '^[^:]*'
    if not formatters[prefix] then
        return 'event not yet implemented: ' .. event
    end
end

--- Someone giving a command: the client, or an account in private message
--- @class github.Caller
--- @field account string? the services account; nil for the client
--- @field admin boolean

--- The client, which may do anything
--- @type github.Caller
local client_caller = {admin = true}

--- Whether a caller manages the project named repo: admins manage all
--- @param caller github.Caller
--- @param repo string
--- @return boolean
local function manages(caller, repo)
    if caller.admin then return true end
    local project = config.projects[repo]
    return project ~= nil and project.managers ~= nil and find_name(project.managers, caller.account) ~= nil
end

--- Whether a caller manages any project
--- @param caller github.Caller
--- @return boolean
local function manages_any(caller)
    if caller.admin then return true end
    for repo in pairs(config.projects) do
        if manages(caller, repo) then return true end
    end
    return false
end

--- The project named repo; a failure when there is none
--- @param repo string
--- @return table
local function find_project(repo)
    local project = config.projects[repo]
    if not project then api.fail('no such project: ' .. repo) end
    return project
end

--- A failure unless name is a channel's on the network
--- @param name string
local function check_channel(name)
    if not api.is_channel(net, name) then api.fail('not a channel: ' .. name) end
end

--- The project named repo, if the caller manages it; a failure if not
--- @param caller github.Caller
--- @param repo string
--- @return table
local function managed_project(caller, repo)
    local project = find_project(repo)
    if not manages(caller, repo) then
        api.fail('you do not manage ' .. repo)
    end
    return project
end

--- Whether an event's name alone, without an action, names some events
--- @param name string
--- @return boolean
local function event_has_actions(name)
    local prefix = name .. ':'
    for event in pairs(all_events) do
        if event:sub(1, #prefix) == prefix then return true end
    end
    return false
end

--- Parse mute criteria, key=value words, into a new mute; a failure for
--- ones that don't make sense
--- @param words string[]
--- @return table
local function parse_mute(words)
    local mute = { rule = {} }
    local seconds = 0

    for _, arg in ipairs(words) do
        local k, v = arg:match('^([^ ]+)=([^ ]+)$')
        if not k then
            api.fail('syntax error near: ' .. arg)
        end
        k = k:lower()
        if 'days' == k then
            local days = tonumber(v)
            if not (days and days >= 0 and days < math.huge) then
                api.fail('bad days: ' .. v)
            end
            seconds = seconds + days * 24 * 60 * 60
        elseif 'hours' == k then
            local hours = tonumber(v)
            if not (hours and hours >= 0 and hours < math.huge) then
                api.fail('bad hours: ' .. v)
            end
            seconds = seconds + hours * 60 * 60
        elseif 'sender' == k then
            mute.rule.sender = v
        elseif 'project' == k then
            if not config.projects[v] then
                api.fail('no such project: ' .. v)
            end
            mute.rule.project = v
        elseif 'event' == k then
            if not (all_events[v] or event_has_actions(v)) then
                api.fail('unknown event: ' .. v)
            end
            mute.rule.event = v
        elseif 'pr' == k then
            mute.rule.pr = math.tointeger(v)
            if not mute.rule.pr then
                api.fail('bad pr: ' .. v)
            end
        elseif 'issue' == k then
            mute.rule.issue = math.tointeger(v)
            if not mute.rule.issue then
                api.fail('bad issue: ' .. v)
            end
        else
            api.fail('unknown criterion: ' .. k)
        end
    end

    if not next(mute.rule) then
        api.fail('no criteria given')
    end

    if seconds == math.huge then
        api.fail('duration too long')
    end

    if seconds > 0 then
        mute.expire = os.time() + seconds
    end
    return mute
end

--- Whether a caller may see and remove a mute: one on a project they
--- manage, or any, for an admin
--- @param caller github.Caller
--- @param mute table
--- @return boolean
local function may_see_mute(caller, mute)
    return caller.admin or mute.rule.project ~= nil and manages(caller, mute.rule.project)
end

--- A command's name and arguments, as /help and the IRC help show them
--- @param command table
--- @return string
local function usage_line(command)
    if command.usage then
        return command.name .. ' ' .. command.usage
    end
    return command.name
end

--- The plugin's commands, in the order /help lists them. Each runs in the
--- client as /gh_<name>, unless client is false. Those with an access
--- also run in private message, as <name>: for admins, or for managers,
--- which admins are too. spec and usage are as for api.command. fn gets
--- the caller and the arguments the spec parses, and returns the lines to
--- reply with, if any; it fails (api.fail) when it can't act. A command
--- that changes a project checks that the caller manages it.
--- @class github.Command
--- @field name string
--- @field spec string
--- @field usage string?
--- @field help string
--- @field access ('admin'|'manager')?
--- @field client boolean?
--- @field complete github.Completion? Tab's candidates for the client's command
--- @field manual table? what /help NAME adds in the client, as for api.command
--- @field fn fun(caller: github.Caller, ...): string[]?

--- What Tab offers for each argument, by kind (completers): the kind of
--- the first, then the second; past them, none, or with rest the last
--- kind again
--- @class github.Completion
--- @field [integer] string
--- @field rest boolean?

--- Whether a caller may use a command in private message
--- @param caller github.Caller
--- @param command github.Command
--- @return boolean
local function may_use(caller, command)
    return command.access == 'manager' or command.access == 'admin' and caller.admin
end

--- @type github.Command[]
local commands
commands = {
    {name = 'help', spec = '$R', usage = '[command]', access = 'manager', client = false,
        help = 'List the commands, or explain one',
        fn = function(caller, name)
            name = name:lower()
            local names = {}
            for _, command in ipairs(commands) do
                if may_use(caller, command) then
                    if command.name == name then
                        return {usage_line(command) .. ' - ' .. command.help}
                    end
                    names[command.name] = true
                end
            end
            return keys_as_lines(names, 'Commands:')
        end},

    {name = 'projects', spec = '', access = 'manager',
        help = 'List the projects',
        fn = function()
            return keys_as_lines(config.projects, 'Projects:')
        end},

    {name = 'add_project', spec = '$g $g', usage = 'repo channel', access = 'admin',
        complete = {'none', 'channel'},
        help = 'Add a project announced in a channel',
        fn = function(_, repo, channel)
            check_channel(channel)
            if config.projects[repo] then
                api.fail('project exists: ' .. repo)
            end
            config.projects[repo] = {
                channel = channel,
                authorized = {},
                events = {},
            }
            save()
            join_if_registered()
            return {'Added ' .. repo}
        end},

    {name = 'set_channel', spec = '$g $g', usage = 'repo channel', access = 'admin',
        complete = {'repo', 'channel'},
        help = "Change a project's channel",
        fn = function(_, repo, channel)
            check_channel(channel)
            local project = find_project(repo)
            local old = project.channel
            project.channel = channel
            save()
            join_if_registered()
            part_if_unused(old)
            return {repo .. ' announces in ' .. channel}
        end},

    {name = 'drop_project', spec = '$g', usage = 'repo', access = 'admin',
        complete = {'repo'},
        help = 'Remove a project',
        fn = function(_, repo)
            local project = find_project(repo)
            config.projects[repo] = nil
            -- its mutes, which no longer apply, and its managers go with it
            for mute_id, mute in pairs(config.mutes) do
                if mute.rule.project == repo then
                    config.mutes[mute_id] = nil
                end
            end
            save()
            part_if_unused(project.channel)
            return {'Removed ' .. repo}
        end},

    {name = 'set_credential', spec = '$g $g', usage = 'authid secret', access = 'admin',
        complete = {'authid', 'none'},
        help = 'Set the webhook secret of an authid',
        fn = function(_, authid, secret)
            config.credentials[authid] = secret
            save()
            return {'Set the secret of ' .. authid}
        end},

    {name = 'drop_credential', spec = '$g', usage = 'authid', access = 'admin',
        complete = {'authid'},
        help = 'Remove a webhook secret and its authorizations',
        fn = function(_, authid)
            if not config.credentials[authid] then
                api.fail('no such authid: ' .. authid)
            end
            config.credentials[authid] = nil
            for _, project in pairs(config.projects) do
                project.authorized[authid] = nil
            end
            save()
            return {'Removed ' .. authid}
        end},

    {name = 'authorize', spec = '$g $g', usage = 'repo authid', access = 'admin',
        complete = {'repo', 'authid'},
        help = 'Let an authid announce a project',
        fn = function(_, repo, authid)
            local project = find_project(repo)
            if not config.credentials[authid] then
                api.fail('no such authid: ' .. authid)
            end
            project.authorized[authid] = true
            save()
            return {authid .. ' may announce ' .. repo}
        end},

    {name = 'deauthorize', spec = '$g $g', usage = 'repo authid', access = 'admin',
        complete = {'repo', 'authorized'},
        help = 'Stop an authid announcing a project',
        fn = function(_, repo, authid)
            local project = find_project(repo)
            project.authorized[authid] = nil
            save()
            return {authid .. ' may not announce ' .. repo}
        end},

    {name = 'add_manager', spec = '$g $g', usage = 'repo account', access = 'admin',
        complete = {'repo', 'account'},
        help = "Let an account manage a project's events, settings and mutes",
        fn = function(_, repo, account)
            local project = find_project(repo)
            project.managers = project.managers or {}
            -- the spelling given last is the one shown
            project.managers[find_name(project.managers, account) or account] = nil
            project.managers[account] = true
            save()
            return {account .. ' manages ' .. repo}
        end},

    {name = 'drop_manager', spec = '$g $g', usage = 'repo account', access = 'admin',
        complete = {'repo', 'manager'},
        help = 'Stop an account managing a project',
        fn = function(_, repo, account)
            local project = find_project(repo)
            local name = project.managers and find_name(project.managers, account)
            if not name then
                api.fail(account .. ' does not manage ' .. repo)
            end
            ---@cast name -nil api.fail raised otherwise
            project.managers[name] = nil
            if not next(project.managers) then project.managers = nil end
            save()
            return {account .. ' no longer manages ' .. repo}
        end},

    {name = 'managers', spec = '$g', usage = 'repo', access = 'manager',
        complete = {'repo'},
        help = "List a project's managers",
        fn = function(_, repo)
            local project = find_project(repo)
            return keys_as_lines(project.managers or {}, 'Managers:')
        end},

    {name = 'add_admin', spec = '$g', usage = 'account',
        complete = {'account'},
        help = 'Let an account set up projects and manage them all, in private message',
        fn = function(_, account)
            config.admins[find_name(config.admins, account) or account] = nil
            config.admins[account] = true
            save()
            return {account .. ' is an admin'}
        end},

    {name = 'drop_admin', spec = '$g', usage = 'account',
        complete = {'admin'},
        help = 'Stop an account being an admin',
        fn = function(_, account)
            local name = find_name(config.admins, account)
            if not name then
                api.fail('not an admin: ' .. account)
            end
            ---@cast name -nil api.fail raised otherwise
            config.admins[name] = nil
            save()
            return {account .. ' is no longer an admin'}
        end},

    {name = 'admins', spec = '', access = 'admin',
        help = 'List the admins',
        fn = function()
            return keys_as_lines(config.admins, 'Admins:')
        end},

    {name = 'events', spec = '$g', usage = 'repo', access = 'manager',
        complete = {'repo'},
        help = 'List the events a project announces',
        fn = function(_, repo)
            local project = find_project(repo)
            return keys_as_lines(project.events, 'Events:')
        end},

    {name = 'list_events', spec = '$R', usage = '[search]', access = 'manager',
        complete = {'search'},
        help = 'List the valid event names, or those containing search',
        fn = function(_, search)
            local events = {}
            for event in pairs(all_events) do
                if event:find(search, 1, true) then
                    events[event] = true
                end
            end
            return keys_as_lines(events, 'Events:')
        end},

    {name = 'event_on', spec = '$g $g', usage = 'repo event[:action]', access = 'manager',
        complete = {'repo', 'new_event'},
        help = 'Announce an event for a project',
        manual = {
            text = {
                'Most events have an action, and each is turned on by itself: issues:opened does not bring '
                    .. 'issues:closed. Tab offers those not yet on, and /gh_list_events lists the names there are.',
            },
            examples = {
                {'/gh_event_on Libera-Chat/rutile push', 'an event without actions'},
                {'/gh_event_on Libera-Chat/rutile pull_request:opened', 'one action of an event'},
            },
            see = {'gh_event_off', 'gh_events', 'gh_list_events', 'gh_event_copy_from_to', 'gh_mute'},
        },
        fn = function(caller, repo, event)
            local project = managed_project(caller, repo)
            if project.events[event] then
                return {'Event already enabled'}
            end
            local problem = event_problem(event)
            if problem then api.fail(problem) end
            project.events[event] = true
            save()
            return {'Event enabled'}
        end},

    {name = 'event_off', spec = '$g $g', usage = 'repo event[:action]', access = 'manager',
        complete = {'repo', 'enabled_event'},
        help = 'Stop announcing an event for a project',
        manual = {
            text = {'To stop some of an event for a while, or for one person, use /gh_mute.'},
            examples = {
                {'/gh_event_off Libera-Chat/rutile push', 'no more pushes'},
                {'/gh_event_off Libera-Chat/rutile issues:labeled', 'one action, leaving the others on'},
            },
            see = {'gh_event_on', 'gh_events', 'gh_mute'},
        },
        fn = function(caller, repo, event)
            local project = managed_project(caller, repo)
            -- an event dropped from github.events.txt can still be turned off
            if not project.events[event] then
                if not all_events[event] then
                    api.fail('unknown event: ' .. event)
                end
                return {'Event already disabled'}
            end
            project.events[event] = nil
            save()
            return {'Event disabled'}
        end},

    --- Short-cut when setting up a new project to copy the settings of a previous project
    {name = 'event_copy_from_to', spec = '$g $g', usage = 'from to', access = 'manager',
        complete = {'repo', 'repo'},
        help = "Copy one project's events to another",
        fn = function(caller, repo_src, repo_dst)
            local src = find_project(repo_src)
            local dst = managed_project(caller, repo_dst)
            dst.events = tablex.copy(src.events)
            save()
            return {'Copied the events of ' .. repo_src .. ' to ' .. repo_dst}
        end},

    {name = 'settings', spec = '$g', usage = 'repo', access = 'manager',
        complete = {'repo'},
        help = "List a project's settings, with their values",
        fn = function(_, repo)
            local project = find_project(repo)
            local lines = {}
            for name, setting in tablex.sort(settings) do
                table.insert(lines, name .. '=' .. setting.show(get_setting(project, name))
                    .. ' - ' .. setting.help .. ': ' .. setting.expects)
            end
            return lines
        end},

    {name = 'set', spec = '$g $g $g', usage = 'repo setting value', access = 'manager',
        complete = {'repo', 'setting', 'setting_value'},
        help = "Change one of a project's settings, as the settings command lists them",
        fn = function(caller, repo, name, word)
            local project = managed_project(caller, repo)
            local setting = settings[name]
            if not setting then api.fail('no such setting: ' .. name) end
            local value = setting.parse(word)
            if value == nil then
                api.fail('bad ' .. name .. ': ' .. word .. ', not ' .. setting.expects)
            end
            project[name] = value
            save()
            return {name .. ' for ' .. repo .. ' is now ' .. setting.show(value)}
        end},

    {name = 'mute', spec = '$r', usage = 'key=value...', access = 'manager',
        complete = {'criterion', rest = true},
        help = 'Stop announcing events matching every criterion given: project, sender, pr, issue, \z
                and event, a full name or an event for all its actions; \z
                for days= and hours= added together, or until unmuted. \z
                Only admins may leave out the project.',
        manual = {
            text = {
                'Each criterion is one word, key=value, and an event is muted when all of them match. You can give '
                    .. 'several mutes; an event is announced only if none matches it.',
                'It lasts for the days and hours given, or without them until /gh_unmute.',
            },
            examples = {
                {'/gh_mute sender=dependabot[bot]', 'one account, in every project'},
                {'/gh_mute project=Libera-Chat/rutile event=issues days=1', 'one kind of event, for a day'},
                {'/gh_mute project=Libera-Chat/rutile pr=12 hours=6', 'one busy pull request'},
            },
            sections = {{
                title = 'Criteria',
                {'project=', 'a project here, as owner/name'},
                {'sender=', 'the GitHub account that did it'},
                {'event=', 'an event with its action, issues:opened, or alone for all its actions'},
                {'pr=, issue=', 'a pull request or an issue, by number'},
                {'days=, hours=', 'how long it lasts, added together'},
            }},
            see = {'gh_mutes', 'gh_unmute', 'gh_event_off'},
        },
        fn = function(caller, criteria)
            local mute = parse_mute(split(criteria))
            local project = mute.rule.project
            if project and not manages(caller, project) then
                api.fail('you do not manage ' .. project)
            elseif not (project or caller.admin) then
                api.fail('name a project you manage')
            end
            local mute_id = config.next_mute
            config.next_mute = mute_id + 1
            config.mutes[mute_id] = mute
            save()
            return {'Added mute ' .. mute_id}
        end},

    {name = 'unmute', spec = '$i', usage = 'id', access = 'manager',
        complete = {'mute'},
        help = 'Remove a mute',
        fn = function(caller, id)
            local mute = config.mutes[id]
            if not (mute and may_see_mute(caller, mute)) then
                api.fail('no such mute: ' .. id)
            end
            config.mutes[id] = nil
            save()
            return {'Removed mute ' .. id}
        end},

    {name = 'mutes', spec = '', access = 'manager',
        help = 'List the mutes, with their ids and time left',
        fn = function(caller)
            prune_mutes()
            local result = {}
            for mute_id, mute in tablex.sort(config.mutes) do
                if may_see_mute(caller, mute) then
                    local line = mute_id .. ':'
                    local rule = mute.rule
                    if mute.expire  then line = line .. ' expire=' .. pretty_seconds(mute.expire - os.time()) end
                    if rule.project then line = line .. ' project=' .. rule.project end
                    if rule.sender  then line = line .. ' sender='  .. rule.sender  end
                    if rule.event   then line = line .. ' event='   .. rule.event   end
                    if rule.issue   then line = line .. ' issue='   .. rule.issue   end
                    if rule.pr      then line = line .. ' pr='      .. rule.pr      end
                    table.insert(result, line)
                end
            end
            if not next(result) then
                return {'No mutes'}
            end
            return result
        end},

    {name = 'set_port', spec = '$i', usage = 'port',
        help = 'Set the webhook port, used from the next reload',
        fn = function(_, port)
            if port <= 0 or port > 65535 then
                api.fail('bad port number: ' .. port)
            end
            config.port = port
            save()
            return {'Port ' .. port .. ' from the next reload'}
        end},

    {name = 'debug_on', spec = '',
        help = 'Save request bodies for inspection and replay',
        fn = function()
            config.debug = true
            save()
            return {'Saving request bodies in ' .. cache_dir()}
        end},

    {name = 'debug_off', spec = '',
        help = 'Stop saving request bodies',
        fn = function()
            config.debug = false
            save()
            return {'Not saving request bodies'}
        end},

    {name = 'replay', spec = '$g $g', usage = 'event file',
        complete = {'event_type', 'saved'},
        help = 'Replay an event from a request body saved in debug mode',
        fn = function(_, event, name)
            local raw = file.read(path.join(cache_dir(), name))
            if not raw then
                api.fail('no such file: ' .. name)
            end
            do_notify(nil, nil, event, raw)
        end},
}

--#endregion
--#region COMPLETION

--- The keys of a set, sorted
--- @param set table<string, any>?
--- @return string[]
local function sorted_keys(set)
    local t = {}
    for key in pairs(set or {}) do table.insert(t, key) end
    table.sort(t)
    return t
end

--- The project named by the first argument, if there is one
--- @param words string[]
--- @return table?
local function project_of(words)
    return config.projects[words[1]]
end

--- Every event, and each name with actions on its own, as mutes take them
--- @return string[]
local function event_names()
    local set = {}
    for event in pairs(all_events) do
        set[event] = true
        set[event:match '^[^:]*'] = true
    end
    return sorted_keys(set)
end

--- The accounts the plugin knows: admins and every project's managers
--- @return string[]
local function known_accounts()
    local set = tablex.copy(config.admins)
    for _, project in pairs(config.projects) do
        for account in pairs(project.managers or {}) do set[account] = true end
    end
    return sorted_keys(set)
end

-- The candidates for a mute criterion's value, by key
local criterion_values = {
    project = function() return sorted_keys(config.projects) end,
    event = event_names,
}

--- What Tab offers for each kind of argument, given the arguments before
--- it (nil for the client's default, channels and nicks), and whether a
--- word names something there is, given those before it; without exists,
--- any word does
--- @class github.ArgumentKind
--- @field complete fun(words: string[], seed: string): string[]?
--- @field exists (fun(word: string, earlier: string[]): boolean)?

--- @type table<string, github.ArgumentKind>
local kinds = {
    none = {complete = function() return {} end},
    channel = {
        complete = function() return nil end,
        exists = function(word) return api.is_channel(net, word) end,
    },
    repo = {
        complete = function() return sorted_keys(config.projects) end,
        exists = function(word) return config.projects[word] ~= nil end,
    },
    authid = {
        complete = function() return sorted_keys(config.credentials) end,
        exists = function(word) return config.credentials[word] ~= nil end,
    },
    authorized = {
        complete = function(words)
            local project = project_of(words)
            return sorted_keys(project and project.authorized)
        end,
        exists = function(word, earlier)
            local project = project_of(earlier)
            return project ~= nil and project.authorized[word] ~= nil
        end,
    },
    account = {complete = known_accounts},
    manager = {
        complete = function(words)
            local project = project_of(words)
            return sorted_keys(project and project.managers)
        end,
        exists = function(word, earlier)
            local project = project_of(earlier)
            return project ~= nil and find_name(project.managers or {}, word) ~= nil
        end,
    },
    admin = {
        complete = function() return sorted_keys(config.admins) end,
        exists = function(word) return find_name(config.admins, word) ~= nil end,
    },
    -- list_events searches: any text
    search = {complete = event_names},
    -- a request's event, as GitHub names it, without an action
    event_type = {
        complete = function()
            local set = {}
            for event in pairs(all_events) do set[event:match '^[^:]*'] = true end
            return sorted_keys(set)
        end,
        exists = function(word)
            return not word:find(':', 1, true) and (all_events[word] ~= nil or event_has_actions(word))
        end,
    },
    -- those that can be turned on and aren't
    new_event = {
        complete = function(words)
            local project = project_of(words)
            local t = {}
            for _, event in ipairs(sorted_keys(all_events)) do
                if not (project and project.events[event]) and not event_problem(event) then
                    table.insert(t, event)
                end
            end
            return t
        end,
        exists = function(word) return event_problem(word) == nil end,
    },
    -- an event dropped from the events file can still be turned off
    enabled_event = {
        complete = function(words)
            local project = project_of(words)
            return sorted_keys(project and project.events)
        end,
        exists = function(word, earlier)
            local project = project_of(earlier)
            return all_events[word] ~= nil or project ~= nil and project.events[word] ~= nil
        end,
    },
    setting = {
        complete = function() return sorted_keys(settings) end,
        exists = function(word) return settings[word] ~= nil end,
    },
    -- a value of the setting given second
    setting_value = {
        complete = function(words)
            local setting = settings[words[2]]
            return setting and setting.words or {}
        end,
        exists = function(word, earlier)
            local setting = settings[earlier[2]]
            return setting ~= nil and setting.parse(word) ~= nil
        end,
    },
    -- a key, then its value once the key is typed
    criterion = {
        complete = function(_, seed)
            local key = seed:match '^([^=]*)='
            if not key then
                return {'project=', 'event=', 'sender=', 'pr=', 'issue=', 'days=', 'hours='}
            end
            local values = criterion_values[key:lower()]
            if not values then return {} end
            local t = {}
            for _, value in ipairs(values()) do table.insert(t, key .. '=' .. value) end
            return t
        end,
    },
    mute = {
        complete = function()
            local t = {}
            for mute_id in tablex.sort(config.mutes) do table.insert(t, tostring(mute_id)) end
            return t
        end,
        exists = function(word)
            local id = math.tointeger(tonumber(word))
            return id ~= nil and config.mutes[id] ~= nil
        end,
    },
    -- a request body debug mode saved for the event given first
    saved = {
        complete = function(words)
            -- the event as typed is part of the mask, so a name must still
            -- start with it
            local ok, files = pcall(dir.getfiles, cache_dir(), saved_name(words[1], '*'))
            if not ok then return {} end
            local t = {}
            local prefix = saved_prefix(words[1])
            for _, name in ipairs(files) do
                local base = path.basename(name)
                if base:sub(1, #prefix) == prefix then table.insert(t, base) end
            end
            table.sort(t)
            return t
        end,
        exists = function(word, earlier)
            local prefix = saved_prefix(earlier[1])
            return word:sub(1, #prefix) == prefix and path.isfile(path.join(cache_dir(), word))
        end,
    },
}

--- The kind of argument i, from 1, of a command
--- @param completion github.Completion
--- @param i integer
--- @return string?
local function kind_at(completion, i)
    return completion[i] or completion.rest and completion[#completion] or nil
end

--- A client command's complete and exists, for api.command: Tab's
--- candidates and whether each argument names something there is
--- @param completion github.Completion
--- @return function complete
--- @return function exists
local function argument_hooks(completion)
    local function complete(_, _, seed, words)
        local kind = kind_at(completion, #words + 1)
        if not kind then return {} end
        return kinds[kind].complete(words, seed)
    end
    local function exists(_, i, word, earlier)
        local kind = kind_at(completion, i)
        local check = kind and kinds[kind].exists
        return not check or check(word, earlier)
    end
    return complete, exists
end

--- Commands for private message by name, each with its spec's matcher;
--- set at startup
--- @type table<string, {command: github.Command, match: fun(text: string): {n: integer, [integer]: any}?}>
local irc_commands

--- Answer a command sent in private message by an admin or a manager.
--- They are known by their services account, from the account tag; the
--- rest are ignored.
--- @param msg table PRIVMSG
local function on_privmsg(msg)
    local account = msg.tags.account
    if not account then return end

    -- Only accept direct messages, not those to a channel
    local _, to = api.split_target(net, msg[1])
    if api.is_channel(net, to) then return end

    --- @type github.Caller
    local caller = {account = account, admin = find_name(config.admins, account) ~= nil}
    if not manages_any(caller) then return end

    local name, args = msg[2]:match '^ *([^ ]+) *(.*)$'
    local entry = name and irc_commands[name:lower()]
    if not entry then return end

    local params = entry.match(args)
    local lines
    if not may_use(caller, entry.command) then
        lines = {'only admins may use ' .. entry.command.name}
    elseif params then
        local ok, result = api.try(entry.command.fn, caller, table.unpack(params, 1, params.n))
        lines = ok and (result or {}) or {result}
    else
        lines = {'usage: ' .. usage_line(entry.command)}
    end
    for _, line in ipairs(lines) do
        send('NOTICE', msg.nick, line)
    end
end

--#endregion
--#region STARTUP SEQUENCE

--- @param plugin_api table the hub plugin api
return function(plugin_api)
    api = plugin_api
    net = api.settings {
        network = {type = 'string', required = true, doc = 'The network to announce on.'},
    }.network
    if not api.net(net) then
        api.fail('plugins.custom.github.network: no network ' .. net)
    end

    -- The saved configuration, with defaults for what it lacks. It is
    -- written when a command changes it, not here.
    config = api.load() or {}
    for key, value in pairs(default_config()) do
        if config[key] == nil then config[key] = value end
    end

    -- Populate a set of all the valid event names
    all_events = {}
    for event in io.lines(api.path 'events.txt') do
        all_events[event] = true
    end

    api.on('irc.message', function(ev)
        if ev.net == net and ev.msg.command == 'PRIVMSG' then
            on_privmsg(ev.msg)
        end
    end)

    -- Join channels when we transition to a connected state
    api.on('net.registered', function(ev)
        if ev.net == net then join_channels() end
    end)

    irc_commands = {}
    for _, command in ipairs(commands) do
        if command.access then
            irc_commands[command.name] = {command = command, match = api.matcher(command.spec)}
        end
        if command.client ~= false then
            local client = {
                name = 'gh_' .. command.name, spec = command.spec, help = command.help, usage = command.usage,
                fn = function(_, ...) return command.fn(client_caller, ...) end,
                manual = command.manual,
            }
            if command.complete then
                client.complete, client.exists = argument_hooks(command.complete)
            end
            api.command(client)
        end
    end

    api.view('github', {
        filter = true,
        render = function(ctx, win)
            ncurses.colorset(ncurses.COLOR_BLUE, nil, win)
            win:waddstr('    Project                                  Channel              Events  Managers\n')
            ncurses.attrset(ncurses.WA_NORMAL, 0, win)
            -- names, channels and accounts come over IRC: scrubbed
            local match = api.filter(ctx)
            for key, project in tablex.sort(config.projects) do
                local managers = {}
                for account in tablex.sort(project.managers or {}) do
                    table.insert(managers, scrub(account))
                end
                local names = table.concat(managers, ' ')
                if not match or match(key .. ' ' .. project.channel .. ' ' .. names) then
                    win:waddstr(string.format('%-3s %-40s %-20s %6d  %s\n',
                        get_setting(project, 'enabled') and '' or 'off', scrub(key), scrub(project.channel),
                        tablex.size(project.events), names))
                end
            end
        end,
    })

    -- The previous generation's listener is closed before this one starts
    api.httpd('::1', config.port, on_http)

    -- When the plugin (re)loads and we're already registered then
    -- make sure we're in all the right channels.
    join_if_registered()
end

--#endregion
