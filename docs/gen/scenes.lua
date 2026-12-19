-- The handbook's screenshots, drawn by docs/gen/screens.lua. Each scene
-- is a terminal of cols by rows, the networks snowcone has, and what
-- happens before the screen is taken: play(s) feeds lines from the
-- servers and presses keys. Its picture is written to
-- partials/generated/screens/NAME.adoc, for a page to include.
--
--   s.recv(net, line)   a line from a network's server
--   s.key(k)            a key, as the keymap names it: 'C-n', 'M-1', 't'
--   s.type(text)        each character of text, as keys
--   s.command(text)     a command line run as typed after /
--
-- Lines are given server-time tags by s.at(seconds), from 09:00:00, or
-- 17 seconds after the last without seconds. The clock ticks each second
-- on the way, as snowcone's does.
--
-- A scene with a file is read from it, a hub.toml in a directory of its
-- own, so /config shows it; its networks are the file's. Without one, the
-- configuration is the scene's networks and nothing else.
--
-- A scene with spell = true checks spelling with docs/gen/spell/en, a
-- dictionary of only the words its scenes spell right, so every machine
-- underlines the same words; it needs snowcone built with hunspell.

return {
    {
        name = 'buffer',
        cols = 80, rows = 10,
        networks = {'libera', 'oftc'},
        alt = 'The buffer view of #snowcone on libera, with the status bar below it',
        play = function(s)
            local function msg(nick, text)
                s.recv('libera', s.at() .. ':' .. nick .. '!u@h PRIVMSG #snowcone :' .. text)
            end
            s.recv('libera', s.at(0) .. ':me!u@h JOIN #snowcone')
            s.recv('libera', ':srv 332 me #snowcone :snowcone, a terminal IRC client for operators')
            s.recv('libera', ':srv 353 me = #snowcone :@me alice bob carol dave')
            s.recv('libera', ':srv 366 me #snowcone :End of /NAMES list.')
            s.command 'buffer'
            msg('alice', 'did anyone try the new watch view yet?')
            msg('bob', 'yes, /addwatch with a regex works nicely')
            s.recv('libera', s.at() .. ':erin!u@h JOIN #snowcone')
            msg('carol', 'the connection views filter as you type, too')
            msg('dave', 'and Tab completes the nicks in a /kline reason')
            msg('alice', 'nice. me, can you check the K-Line on 192.0.2.0/24?')
            msg('bob', 'it shows in /bans with who set it')
            s.recv('oftc', s.at() .. ':frank!u@h PRIVMSG me :ping')
        end,
    },
    {
        name = 'typing',
        cols = 80, rows = 5,
        networks = {'libera'},
        spell = true,
        alt = 'A /msg command being typed on the status bar, its misspelled words underlined in red',
        play = function(s)
            s.recv('libera', s.at(0) .. ':me!u@h JOIN #snowcone')
            s.recv('libera', ':srv 353 me = #snowcone :@me alice bob')
            s.recv('libera', ':srv 366 me #snowcone :End of /NAMES list.')
            s.command 'buffer'
            s.recv('libera', s.at() .. ':alice!u@h PRIVMSG #snowcone :me, can you check the K-Line on 192.0.2.0/24?')
            s.key '/'
            s.type 'msg alice the ban is in plcae, I will chekc it next'
        end,
    },
    {
        name = 'placeholders',
        cols = 80, rows = 1,
        networks = {'libera'},
        alt = 'The input line with /dline 1d typed, then placeholders for the address and, in italics, ON, server and reason',
        play = function(s)
            s.key '/'
            s.type 'dline 1d '
        end,
    },
    {
        name = 'detail',
        cols = 80, rows = 20,
        networks = {'libera'},
        alt = 'A WHOIS reply in the detail pane, over the buffer view of #snowcone',
        play = function(s)
            local function msg(nick, text)
                s.recv('libera', s.at() .. ':' .. nick .. '!u@h PRIVMSG #snowcone :' .. text)
            end
            s.recv('libera', s.at(0) .. ':me!u@h JOIN #snowcone')
            s.recv('libera', ':srv 353 me = #snowcone :@me alice bob carol')
            s.recv('libera', ':srv 366 me #snowcone :End of /NAMES list.')
            s.command 'buffer'
            msg('alice', 'did anyone try the new watch view yet?')
            msg('bob', 'yes, /addwatch with a regex works nicely')
            msg('carol', 'the connection views filter as you type, too')
            msg('dave', 'and Tab completes the nicks in a /kline reason')
            msg('alice', 'nice. me, can you check the K-Line on 192.0.2.0/24?')
            msg('bob', 'it shows in /bans with who set it')
            msg('carol', 'click a nick to see who it is')
            s.command 'whois alice'
            s.recv('libera', ':tungsten.libera.chat 311 me alice ~alice 2001:db8::7 * :Alice Example')
            s.recv('libera', ':tungsten.libera.chat 319 me alice :@#snowcone #libera +#lobby')
            s.recv('libera', ':tungsten.libera.chat 312 me alice tungsten.libera.chat :Linz, AT')
            s.recv('libera', ':tungsten.libera.chat 671 me alice :is using a secure connection [TLS_AES_256_GCM_SHA384]')
            s.recv('libera', ':tungsten.libera.chat 330 me alice alice :is logged in as')
            s.recv('libera', ':tungsten.libera.chat 317 me alice 75 1767250800 :seconds idle, signon time')
            s.recv('libera', ':tungsten.libera.chat 318 me alice :End of /WHOIS list.')
        end,
    },
    {
        name = 'cliconn',
        cols = 142, rows = 14,
        networks = {'libera'},
        alt = 'The cliconn view: recent connections, one marked by a watch, two of them gone',
        play = function(s)
            -- a server notice, at a time s.at gives, or 17 seconds on
            local function notice(when, server, text)
                s.recv('libera', (when or s.at()) .. ':' .. server .. '.libera.chat NOTICE * :*** Notice -- ' .. text)
            end
            local function connect(when, server, nick, user, host, ip, account, real)
                notice(when, server, string.format('Client connecting: %s (%s@%s) [%s] {?} <%s> [%s]',
                    nick, user, host, ip, account, real))
            end
            s.command 'addwatch \'badbot\' yellow'
            -- a minute of the network's usual traffic, for the rates
            local servers = {'tungsten', 'osmium', 'lead', 'cadmium', 'zinc', 'iridium'}
            for i = 1, 75 do
                connect(s.at(i * 0.8), servers[i % #servers + 1], 'guest' .. i * 37 % 1000, '~g',
                    'host-' .. i .. '.example.com', '198.51.100.' .. i, '*', 'guest')
                if i % 3 == 0 then
                    notice(s.at(i * 0.8 + 0.3), servers[i % 4 + 1], string.format(
                        'Client exiting: guest%d (~g@host-%d.example.com) [Quit: bye] [198.51.100.%d]',
                        (i - 2) * 37 % 1000, i - 2, i - 2))
                end
            end
            connect(s.at(61.7), 'tungsten', 'quill', '~quill', 'cpe-198-51-100-7.example.net', '198.51.100.7', 'quill', 'Quill')
            connect(s.at(63.4), 'osmium', 'mnemo', 'mnemo', '2001:db8:4::20', '2001:db8:4::20', '*', 'mnemo')
            connect(s.at(65.1), 'lead', 'badbot42', '~bb', '203.0.113.9', '203.0.113.9', '*', 'free stuff')
            connect(s.at(66.8), 'tungsten', 'tess', '~tess', 'host-192-0-2-40.example.org', '192.0.2.40', 'tess', 'Tess')
            notice(s.at(68.5), 'lead', 'Client exiting: badbot42 (~bb@203.0.113.9) [K-Lined] [203.0.113.9]')
            connect(s.at(70.2), 'cadmium', 'rowan', '~rowan', 'gateway/web/irccloud.com/x-abc', '255.255.255.255', 'rowan', 'Rowan')
            connect(s.at(71.9), 'osmium', 'mnemo', 'mnemo', '2001:db8:4::20', '2001:db8:4::20', '*', 'mnemo')
            connect(s.at(73.6), 'tungsten', 'pixel', '~px', '198.51.100.88', '198.51.100.88', '*', 'pixel')
            notice(s.at(75.3), 'tungsten', 'Client exiting: pixel (~px@198.51.100.88) [Quit: bye] [198.51.100.88]')
            connect(s.at(77.0), 'zinc', 'juniper', '~jun', 'user/juniper', '192.0.2.77', 'juniper', 'Juniper')
            s.command 'cliconn'
        end,
    },
    {
        name = 'connload',
        cols = 90, rows = 8,
        networks = {'libera'},
        alt = 'The connload view: each server\'s connection rates, with a burst on one of them',
        play = function(s)
            -- connections at random times, each server at its own rate
            local rates = {tungsten = 1.2, osmium = 0.9, lead = 0.6, cadmium = 0.5, zinc = 0.4, iridium = 0.3}
            local arrivals = {}
            local function arrive(server, from, to, rate)
                for second = from, to - 1 do
                    for _ = 1, 8 do
                        if math.random() < rate / 8 then
                            table.insert(arrivals, {second + math.random(), server})
                        end
                    end
                end
            end
            -- five minutes of the network's usual traffic, then a burst on lead
            for _, server in ipairs {'tungsten', 'osmium', 'lead', 'cadmium', 'zinc', 'iridium'} do
                arrive(server, 0, 330, rates[server])
            end
            arrive('lead', 305, 325, 4)
            table.sort(arrivals, function(a, b) return a[1] < b[1] end)
            for i, arrival in ipairs(arrivals) do
                s.recv('libera', s.at(arrival[1]) .. ':' .. arrival[2] .. '.libera.chat NOTICE * :*** Notice -- '
                    .. string.format('Client connecting: guest%d (~g@host-%d.example.com) [198.51.100.%d] {?} <*> [guest]',
                        i, i, i % 250 + 1))
            end
            s.at(330)
            s.command 'connload'
        end,
    },
    {
        name = 'config',
        cols = 80, rows = 26,
        networks = {'libera'},
        file = [==[
# snowcone's configuration
[ui]
profile = 'chat'

[mention]
patterns = ['snowcone']

[[networks]]
id = 'libera'
socket = {type = 'tcp', host = 'irc.libera.chat', port = 6697}
identity = {nick = 'me', user = 'me', realname = 'Me Example'}
quit_message = 'bye'
]==],
        alt = 'The configuration pane, with two changes staged in yellow, over the buffer view',
        play = function(s)
            local function msg(nick, text)
                s.recv('libera', s.at() .. ':' .. nick .. '!u@h PRIVMSG #snowcone :' .. text)
            end
            s.recv('libera', s.at(0) .. ':me!u@h JOIN #snowcone')
            s.recv('libera', ':srv 353 me = #snowcone :@me alice bob carol')
            s.recv('libera', ':srv 366 me #snowcone :End of /NAMES list.')
            s.command 'buffer'
            msg('alice', 'is the rounded status bar any good?')
            msg('bob', 'try it: /set ui.separators rounded')
            msg('carol', 'and /config to see what you changed before you save')
            msg('alice', 'nice, the pane shows it in yellow')
            msg('bob', '/config discard if you change your mind')
            msg('dave', 'does it keep my comments when it saves?')
            msg('carol', 'yes, and the order of everything')
            msg('dave', 'great, trying it now')
            msg('alice', 'diff shows the lines it would change')
            msg('bob', 'and ? says what each setting is for')
            s.command 'set ui.separators rounded'
            s.command 'set ui.theme modern'
            s.command 'config'
        end,
    },
}
