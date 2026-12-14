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

local file = require 'pl.file'
local json = require 'json'
local path = require 'pl.path'
local sha256 = myopenssl.get_digest 'sha256'
local tablex = require 'pl.tablex'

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
--- @param new_config table
local function save_config(new_config)
    api.save(new_config)
end

--- Send a command to the configured network
local function send(command, ...)
    return api.send(net, command, ...)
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
    created = '03', opened = '03', commented = '03',
    deleted = '04', closed = '04', removed = '04',
    reopened = '06',
    ['force pushed'] = '08',
}

--- IRC colours of a check suite's or workflow run's conclusions, with _
--- as spaces
local conclusion_colors = {
    success = '03',
    failure = '04',
    ['timed out'] = '04',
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
    if pruned then save_config(config) end
end

--- Set x_target, x_commit_id and x_action for a check suite or workflow
--- run: the PR or branch it ran for, its commit, and its state
--- @param body table event payload
--- @param run table its check_suite or workflow_run
local function describe_run(body, run)
    local top_pr = run.pull_requests[1]
    body.x_commit_id = format_commit_id(run.head_sha)
    if top_pr then
        body.x_target = interpolate(top_pr, "PR #{#.number}")
    elseif run.head_branch then
        body.x_target = '\x0302' .. interpolate(run, '{.head_branch}') .. '\x0f'
    else
        body.x_target = 'commit'
    end

    if body.action == 'completed' then
        body.x_action = format_conclusion(run.conclusion)
    else
        body.x_action = format_action(body.action)
    end
end

local common_prefix = '[{.repository.owner.login}/\x02{.repository.name}\x02] '
local action_prefix = common_prefix .. '\x02{.sender.login}\x02 {#.x_action} '

--- A commit's summary: the first line of its message
--- @param commit table
--- @return string
local function commit_summary(commit)
    return commit.message:match '^%s*([^\r\n]*)'
end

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
    return {interpolate(body,
        action_prefix .. what .. on .. ': {.comment.body} - \x0308{#.comment.html_url}')}
end

--- Functions for generating an announcement message for each supported event type
--- @type table<string, fun(body: table): string[]?>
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

        local messages = {interpolate(body,
            action_prefix .. '{#.x_n}\x0302{.x_target}\x0f {#.x_after}: {.x_summary} - \x0308{#.compare}')}
        for i = n-1, 1, -1 do
            local repl = {
                x_id = format_commit_id(body.commits[i].id),
                x_summary = commit_summary(body.commits[i]),
            }
            table.insert(messages, interpolate(repl, '... {#.x_id}: {.x_summary}'))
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
        local resolved = body.action == 'closed' and body.issue.state_reason == 'completed'
        body.x_action = format_action(resolved and 'resolved' or body.action)
        return {interpolate(body,
            action_prefix .. 'issue #{#.issue.number}: \x02{.issue.title}\x02 - \x0308{#.issue.html_url}')}
    end,

    pull_request_review = function(body)
        local approved = body.action == 'submitted' and body.review.state == 'approved'
        body.x_action = format_action(approved and 'approved' or body.action)
        return {interpolate(body,
            action_prefix .. (approved and '' or 'review on ') .. 'PR #{#.pull_request.number} \z
            ({.pull_request.title})' .. (body.review.body and ': {.review.body}' or '') .. ' \z
            - \x0308{#.review.html_url}')}
    end,

    pull_request = function(body)
        local merged = body.action == 'closed' and body.pull_request.merged
        body.x_action = format_action(merged and 'merged' or body.action)
        return {interpolate(body,
            action_prefix .. 'PR #{#.pull_request.number}: {.pull_request.title} - \x0308{#.pull_request.html_url}')}
    end,

    check_suite = function(body)
        describe_run(body, body.check_suite)
        return {interpolate(body,
            common_prefix .. 'Check suite \x02{.check_suite.app.name}\x02 for {#.x_target} \z
            {#.x_commit_id}: {#.x_action}')}
    end,

    workflow_run = function(body)
        describe_run(body, body.workflow_run)
        return {interpolate(body,
            common_prefix .. 'Workflow \x02{.workflow_run.name}\x02 for {#.x_target} \z
            {#.x_commit_id}: {#.x_action} - \x0308{#.workflow_run.html_url}')}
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
    -- simple mode decodes null as nil, so an absent field and a null one
    -- are the same (luajson's default gives a sentinel, which is truthy)
    local body = json.decode(raw_body, json.decode.simple)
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
        local filename = path.join(cache_dir(), 'gh-notify-' .. event .. '-' .. delivery .. '.json')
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
    if project and project.events[full_event] then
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

        messages = formatter(body)
    end

    if messages then
        local n = math.min(project.push_limit, #messages)
        for i = 1, n do
            local ok, err = pcall(send, 'NOTICE', project.channel, messages[i])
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
        if not (secret and signature == 'sha256=' .. hexbytes(sha256:hmac(body, secret))) then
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

--- The name in a set of accounts or channels that matches name: the same
--- with IRC's rfc1459 casemapping, as services compare account names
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

--- Leave a channel that no project announces in any more. Not being
--- connected is no matter: registering joins only the channels in use.
--- @param channel string
local function part_if_unused(channel)
    local channels = {}
    for _, project in pairs(config.projects) do
        channels[project.channel] = true
    end
    if not find_name(channels, channel) then
        pcall(send, 'PART', channel)
    end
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

--- The project named repo, or nil and why there is none
--- @param repo string
--- @return table?, string?
local function find_project(repo)
    local project = config.projects[repo]
    if project then return project end
    return nil, 'no such project: ' .. repo
end

--- The project named repo, if the caller manages it, or nil and why not
--- @param caller github.Caller
--- @param repo string
--- @return table?, string?
local function managed_project(caller, repo)
    local project, err = find_project(repo)
    if not project then return nil, err end
    if not manages(caller, repo) then
        return nil, 'you do not manage ' .. repo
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

--- Parse mute criteria, key=value words, into a new mute
--- @param words string[]
--- @return table?, string?
local function parse_mute(words)
    local mute = { rule = {} }
    local seconds = 0

    for _, arg in ipairs(words) do
        local k, v = arg:match('^([^ ]+)=([^ ]+)$')
        if not k then
            return nil, 'syntax error near: ' .. arg
        end
        k = k:lower()
        if 'days' == k then
            local days = tonumber(v)
            if not (days and days >= 0 and days < math.huge) then
                return nil, 'bad days: ' .. v
            end
            seconds = seconds + days * 24 * 60 * 60
        elseif 'hours' == k then
            local hours = tonumber(v)
            if not (hours and hours >= 0 and hours < math.huge) then
                return nil, 'bad hours: ' .. v
            end
            seconds = seconds + hours * 60 * 60
        elseif 'sender' == k then
            mute.rule.sender = v
        elseif 'project' == k then
            if not config.projects[v] then
                return nil, 'no such project: ' .. v
            end
            mute.rule.project = v
        elseif 'event' == k then
            if not (all_events[v] or event_has_actions(v)) then
                return nil, 'unknown event: ' .. v
            end
            mute.rule.event = v
        elseif 'pr' == k then
            mute.rule.pr = math.tointeger(v)
            if not mute.rule.pr then
                return nil, 'bad pr: ' .. v
            end
        elseif 'issue' == k then
            mute.rule.issue = math.tointeger(v)
            if not mute.rule.issue then
                return nil, 'bad issue: ' .. v
            end
        else
            return nil, 'unknown criterion: ' .. k
        end
    end

    if not next(mute.rule) then
        return nil, 'no criteria given'
    end

    if seconds == math.huge then
        return nil, 'duration too long'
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
--- reply with, if any, or nil and why it couldn't act. A command that
--- changes a project checks that the caller manages it.
--- @class github.Command
--- @field name string
--- @field spec string
--- @field usage string?
--- @field help string
--- @field access ('admin'|'manager')?
--- @field client boolean?
--- @field fn fun(caller: github.Caller, ...): string[]?, string?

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
        help = 'Add a project announced in a channel',
        fn = function(_, repo, channel)
            if config.projects[repo] then
                return nil, 'project exists: ' .. repo
            end
            config.projects[repo] = {
                channel = channel,
                authorized = {},
                events = {},
                push_limit = 1,
            }
            save_config(config)
            join_channels()
            return {'Added ' .. repo}
        end},

    {name = 'set_channel', spec = '$g $g', usage = 'repo channel', access = 'admin',
        help = "Change a project's channel",
        fn = function(_, repo, channel)
            local project, err = find_project(repo)
            if not project then return nil, err end
            local old = project.channel
            project.channel = channel
            save_config(config)
            join_channels()
            part_if_unused(old)
            return {repo .. ' announces in ' .. channel}
        end},

    {name = 'drop_project', spec = '$g', usage = 'repo', access = 'admin',
        help = 'Remove a project',
        fn = function(_, repo)
            local project, err = find_project(repo)
            if not project then return nil, err end
            config.projects[repo] = nil
            -- its mutes, which no longer apply, and its managers go with it
            for mute_id, mute in pairs(config.mutes) do
                if mute.rule.project == repo then
                    config.mutes[mute_id] = nil
                end
            end
            save_config(config)
            part_if_unused(project.channel)
            return {'Removed ' .. repo}
        end},

    {name = 'set_credential', spec = '$g $g', usage = 'authid secret', access = 'admin',
        help = 'Set the webhook secret of an authid',
        fn = function(_, authid, secret)
            config.credentials[authid] = secret
            save_config(config)
            return {'Set the secret of ' .. authid}
        end},

    {name = 'drop_credential', spec = '$g', usage = 'authid', access = 'admin',
        help = 'Remove a webhook secret and its authorizations',
        fn = function(_, authid)
            if not config.credentials[authid] then
                return nil, 'no such authid: ' .. authid
            end
            config.credentials[authid] = nil
            for _, project in pairs(config.projects) do
                project.authorized[authid] = nil
            end
            save_config(config)
            return {'Removed ' .. authid}
        end},

    {name = 'authorize', spec = '$g $g', usage = 'repo authid', access = 'admin',
        help = 'Let an authid announce a project',
        fn = function(_, repo, authid)
            local project, err = find_project(repo)
            if not project then return nil, err end
            if not config.credentials[authid] then
                return nil, 'no such authid: ' .. authid
            end
            project.authorized[authid] = true
            save_config(config)
            return {authid .. ' may announce ' .. repo}
        end},

    {name = 'deauthorize', spec = '$g $g', usage = 'repo authid', access = 'admin',
        help = 'Stop an authid announcing a project',
        fn = function(_, repo, authid)
            local project, err = find_project(repo)
            if not project then return nil, err end
            project.authorized[authid] = nil
            save_config(config)
            return {authid .. ' may not announce ' .. repo}
        end},

    {name = 'add_manager', spec = '$g $g', usage = 'repo account', access = 'admin',
        help = "Let an account manage a project's events, push limit and mutes",
        fn = function(_, repo, account)
            local project, err = find_project(repo)
            if not project then return nil, err end
            project.managers = project.managers or {}
            -- the spelling given last is the one shown
            project.managers[find_name(project.managers, account) or account] = nil
            project.managers[account] = true
            save_config(config)
            return {account .. ' manages ' .. repo}
        end},

    {name = 'drop_manager', spec = '$g $g', usage = 'repo account', access = 'admin',
        help = 'Stop an account managing a project',
        fn = function(_, repo, account)
            local project, err = find_project(repo)
            if not project then return nil, err end
            local name = project.managers and find_name(project.managers, account)
            if not name then
                return nil, account .. ' does not manage ' .. repo
            end
            project.managers[name] = nil
            if not next(project.managers) then project.managers = nil end
            save_config(config)
            return {account .. ' no longer manages ' .. repo}
        end},

    {name = 'managers', spec = '$g', usage = 'repo', access = 'manager',
        help = "List a project's managers",
        fn = function(_, repo)
            local project, err = find_project(repo)
            if not project then return nil, err end
            return keys_as_lines(project.managers or {}, 'Managers:')
        end},

    {name = 'add_admin', spec = '$g', usage = 'account',
        help = 'Let an account set up projects and manage them all, in private message',
        fn = function(_, account)
            config.admins[find_name(config.admins, account) or account] = nil
            config.admins[account] = true
            save_config(config)
            return {account .. ' is an admin'}
        end},

    {name = 'drop_admin', spec = '$g', usage = 'account',
        help = 'Stop an account being an admin',
        fn = function(_, account)
            local name = find_name(config.admins, account)
            if not name then
                return nil, 'not an admin: ' .. account
            end
            config.admins[name] = nil
            save_config(config)
            return {account .. ' is no longer an admin'}
        end},

    {name = 'admins', spec = '', access = 'admin',
        help = 'List the admins',
        fn = function()
            return keys_as_lines(config.admins, 'Admins:')
        end},

    {name = 'events', spec = '$g', usage = 'repo', access = 'manager',
        help = 'List the events a project announces',
        fn = function(_, repo)
            local project, err = find_project(repo)
            if not project then return nil, err end
            return keys_as_lines(project.events, 'Events:')
        end},

    {name = 'list_events', spec = '$R', usage = '[search]', access = 'manager',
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
        help = 'Announce an event for a project',
        fn = function(caller, repo, event)
            local project, err = managed_project(caller, repo)
            if not project then return nil, err end
            if project.events[event] then
                return {'Event already enabled'}
            end
            local problem = event_problem(event)
            if problem then return nil, problem end
            project.events[event] = true
            save_config(config)
            return {'Event enabled'}
        end},

    {name = 'event_off', spec = '$g $g', usage = 'repo event[:action]', access = 'manager',
        help = 'Stop announcing an event for a project',
        fn = function(caller, repo, event)
            local project, err = managed_project(caller, repo)
            if not project then return nil, err end
            -- an event dropped from github.events.txt can still be turned off
            if not project.events[event] then
                if not all_events[event] then
                    return nil, 'unknown event: ' .. event
                end
                return {'Event already disabled'}
            end
            project.events[event] = nil
            save_config(config)
            return {'Event disabled'}
        end},

    --- Short-cut when setting up a new project to copy the settings of a previous project
    {name = 'event_copy_from_to', spec = '$g $g', usage = 'from to', access = 'manager',
        help = "Copy one project's events to another",
        fn = function(caller, repo_src, repo_dst)
            local src, err = find_project(repo_src)
            if not src then return nil, err end
            local dst, err2 = managed_project(caller, repo_dst)
            if not dst then return nil, err2 end
            dst.events = tablex.copy(src.events)
            save_config(config)
            return {'Copied the events of ' .. repo_src .. ' to ' .. repo_dst}
        end},

    {name = 'get_push_limit', spec = '$g', usage = 'repo', access = 'manager',
        help = 'Show how many lines one event may announce',
        fn = function(_, repo)
            local project, err = find_project(repo)
            if not project then return nil, err end
            return {'Push limit for ' .. repo .. ' is ' .. project.push_limit}
        end},

    {name = 'set_push_limit', spec = '$g $i', usage = 'repo limit', access = 'manager',
        help = 'Set how many lines one event may announce, from 1 to 20',
        fn = function(caller, repo, limit)
            local project, err = managed_project(caller, repo)
            if not project then return nil, err end
            if limit < 1 or 20 < limit then
                return nil, 'limit out of bounds: from 1 to 20'
            end
            project.push_limit = limit
            save_config(config)
            return {'Push limit for ' .. repo .. ' is now ' .. project.push_limit}
        end},

    {name = 'mute', spec = '$r', usage = 'key=value...', access = 'manager',
        help = 'Stop announcing events matching every criterion given: project, sender, pr, issue, \z
                and event, a full name or an event for all its actions; \z
                for days= and hours= added together, or until unmuted. \z
                Only admins may leave out the project.',
        fn = function(caller, criteria)
            local mute, err = parse_mute(split(criteria))
            if not mute then return nil, err end
            local project = mute.rule.project
            if project and not manages(caller, project) then
                return nil, 'you do not manage ' .. project
            elseif not (project or caller.admin) then
                return nil, 'name a project you manage'
            end
            local mute_id = config.next_mute
            config.next_mute = mute_id + 1
            config.mutes[mute_id] = mute
            save_config(config)
            return {'Added mute ' .. mute_id}
        end},

    {name = 'unmute', spec = '$i', usage = 'id', access = 'manager',
        help = 'Remove a mute',
        fn = function(caller, id)
            local mute = config.mutes[id]
            if not (mute and may_see_mute(caller, mute)) then
                return nil, 'no such mute: ' .. id
            end
            config.mutes[id] = nil
            save_config(config)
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
                return nil, 'bad port number: ' .. port
            end
            config.port = port
            save_config(config)
            return {'Port ' .. port .. ' from the next reload'}
        end},

    {name = 'debug_on', spec = '',
        help = 'Save request bodies for inspection and replay',
        fn = function()
            config.debug = true
            save_config(config)
            return {'Saving request bodies in ' .. cache_dir()}
        end},

    {name = 'debug_off', spec = '',
        help = 'Stop saving request bodies',
        fn = function()
            config.debug = false
            save_config(config)
            return {'Not saving request bodies'}
        end},

    {name = 'replay', spec = '$g $g', usage = 'event file',
        help = 'Replay an event from a request body saved in debug mode',
        fn = function(_, event, name)
            local raw = file.read(path.join(cache_dir(), name))
            if not raw then
                return nil, 'no such file: ' .. name
            end
            do_notify(nil, nil, event, raw)
        end},
}

--- Commands for private message by name, each with its spec's matcher;
--- set at startup
--- @type table<string, {command: github.Command, match: fun(args: string, params: table): boolean}>
local irc_commands

--- Answer a command sent in private message by an admin or a manager.
--- They are known by their services account, from the account tag; the
--- rest are ignored.
--- @param msg table PRIVMSG
local function on_privmsg(msg)
    local account = msg.tags.account
    if not account then return end

    -- Only accept direct messages, not those to a channel
    if msg[1]:match '^[@+]*[#&]' then return end

    --- @type github.Caller
    local caller = {account = account, admin = find_name(config.admins, account) ~= nil}
    if not manages_any(caller) then return end

    local name, args = msg[2]:match '^ *([^ ]+) *(.*)$'
    local entry = name and irc_commands[name:lower()]
    if not entry then return end

    local params = {}
    local lines, problem
    if not may_use(caller, entry.command) then
        problem = 'only admins may use ' .. entry.command.name
    elseif entry.match(args, params) then
        lines, problem = entry.command.fn(caller, table.unpack(params))
    else
        problem = 'usage: ' .. usage_line(entry.command)
    end
    for _, line in ipairs(lines or {problem}) do
        send('NOTICE', msg.nick, line)
    end
end

--#endregion
--#region STARTUP SEQUENCE

--- @param plugin_api table the hub plugin api
return function(plugin_api)
    api = plugin_api
    net = api.config.network
    if not net then
        error('set the network to announce on in [plugins.custom.github] network', 0)
    end

    -- Install a default configuration if one doesn't exist
    config = api.load() or {}
    if not config.debug         then config.debug       = false end
    if not config.projects      then config.projects    = {}    end
    if not config.credentials   then config.credentials = {}    end
    if not config.port          then config.port        = 8000  end
    if not config.mutes         then config.mutes       = {}    end
    if not config.next_mute     then config.next_mute   = 1     end
    if not config.admins        then config.admins      = {}    end
    save_config(config)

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

    local mkcommand = HUB.current.gen.require 'hub.lib.mkcommand'
    irc_commands = {}
    for _, command in ipairs(commands) do
        if command.access then
            irc_commands[command.name] = {command = command, match = (mkcommand(command.spec))}
        end
        if command.client ~= false then
            api.command('gh_' .. command.name, command.spec, function(_, ...)
                local lines, problem = command.fn(client_caller, ...)
                if problem then error(problem, 0) end
                for _, line in ipairs(lines or {}) do
                    api.log('%s', line)
                end
            end, command.help, command.usage)
        end
    end

    api.view('github', {
        render = function(_, win)
            ncurses.colorset(ncurses.COLOR_BLUE, nil, win)
            win:waddstr('    Project                                  Channel              Events  Managers\n')
            ncurses.attrset(ncurses.WA_NORMAL, 0, win)
            -- names, channels and accounts come over IRC: scrubbed
            for key, project in tablex.sort(config.projects) do
                local managers = {}
                for account in tablex.sort(project.managers or {}) do
                    table.insert(managers, scrub(account))
                end
                win:waddstr(string.format('    %-40s %-20s %6d  %s\n', scrub(key), scrub(project.channel),
                    tablex.size(project.events), table.concat(managers, ' ')))
            end
        end,
    })

    -- The previous generation's listener is closed before this one starts
    api.httpd('::1', config.port, on_http)

    -- When the plugin (re)loads and we're already connected then
    -- make sure we're in all the right channels.
    pcall(join_channels)
end

--#endregion
