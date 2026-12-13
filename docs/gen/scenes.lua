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
-- Lines are given server-time tags by s.at(seconds), from 09:00:00.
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
}
