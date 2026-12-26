// Integration tests for the Lua bindings that run on the event loop: real
// Lua, real connection machinery, and local servers.
//
// - snowcone.connect (client/irc/session.cpp): the callback contract
//   around a local close (a callback that closes the connection gets no
//   further events, the session ends with END and nil rather than a read
//   error, and once it ends the connection is closed, even with a write in
//   flight); progress through proxies and WebSocket; and the arguments it
//   refuses before starting anything
// - snowcone.execute (client/process.cpp)
// - snowcone.newtimer (client/timer.cpp): delays, cancellation with a
//   completion already queued, and collected or finalized timers

#include "irc/session.hpp"
#include "net/sctp.hpp"
#include "process.hpp"
#include "runtime.hpp"
#include "safecall.hpp"
#include "timer.hpp"

#include <myopenssl.hpp>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>
}

#include <boost/asio.hpp>
#include <boost/beast/core.hpp>
#include <boost/beast/http.hpp>
#include <boost/beast/websocket.hpp>

#include <cstdlib>
#include <functional>
#include <iostream>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

// ---- test scaffolding

namespace asio = boost::asio;

namespace {

/// The event loop and Lua state the bindings run on, set up as App does:
/// handlers still pending are destroyed while Lua is open
struct Harness
{
    struct IoContext : asio::io_context
    {
        using asio::execution_context::shutdown;
    };
    IoContext io;
    lua_State* const L = luaL_newstate();
    int const failures = safecall_failures();

    Harness()
    {
        luaL_openlibs(L);
        luaL_requiref(L, "myopenssl", luaopen_myopenssl, 1);
        lua_pop(L, 1);
        set_io_context(L, io);
        // connect, execute and newtimer, as globals
        lua_pushglobaltable(L);
        for (auto const lib : {session_lib, process_lib, timer_lib})
        {
            luaL_setfuncs(L, lib, 0);
        }
        lua_pop(L, 1);
    }

    ~Harness()
    {
        io.shutdown();
        lua_close(L);
    }

    Harness(Harness const&) = delete;
    auto operator=(Harness const&) -> Harness& = delete;

    /// Whether a callback raised an error since this was set up
    auto callback_failed() const -> bool
    {
        return safecall_failures() != failures;
    }
};

using tcp = asio::ip::tcp;

struct Observed
{
    std::string received;
    bool server_saw_end = false;
};

using Sock = std::shared_ptr<tcp::socket>;

void read_until_end(Sock sock, std::shared_ptr<Observed> seen)
{
    auto buf = std::make_shared<std::array<char, 65536>>();
    sock->async_read_some(asio::buffer(*buf), [sock, seen, buf](boost::system::error_code ec, std::size_t n) {
        seen->received.append(buf->data(), n);
        if (ec)
        {
            seen->server_saw_end = true;
        }
        else
        {
            read_until_end(sock, seen);
        }
    });
}

struct Scenario
{
    char const* name;
    char const* lua;
    std::function<void(Sock, std::shared_ptr<Observed>)> server;
    char const* expected_events;
    std::function<bool(Observed const&)> check;
};

auto write_then(Sock sock, std::string data, std::function<void()> next) -> void
{
    auto text = std::make_shared<std::string>(std::move(data));
    asio::async_write(*sock, asio::buffer(*text), [sock, text, next = std::move(next)](auto, auto) { next(); });
}

// Reads the client's method offer and accepts none of them
void read_then_refuse_socks(Sock sock)
{
    auto buf = std::make_shared<std::array<char, 3>>();
    asio::async_read(*sock, asio::buffer(*buf), [sock, buf](boost::system::error_code, std::size_t) {
        write_then(sock, std::string{"\x05\xff", 2}, [sock] {});
    });
}

auto const prelude = R"lua(
events = {}
local function log(s) events[#events + 1] = s end
)lua";

auto const quiet_connect = R"lua(
function connect(socket, layers, cb)
  local connected
  return connect_raw(socket, layers, function(ev, ...)
    if ev ~= 'PROGRESS' then connected = true; return cb(ev, ...) end
    if connected then log('late PROGRESS') end
  end)
end
)lua";

auto run(Scenario const& s) -> bool
{
    Harness h;
    auto& io = h.io;
    auto const L = h.L;

    tcp::acceptor acceptor{io, {asio::ip::make_address("127.0.0.1"), 0}};
    auto const port = acceptor.local_endpoint().port();
    auto const seen = std::make_shared<Observed>();

    auto sock = std::make_shared<tcp::socket>(io);
    if (s.server) // scenarios that don't connect have no server side
    {
        acceptor.async_accept(*sock, [&](boost::system::error_code ec) {
            if (!ec)
            {
                s.server(sock, seen);
            }
        });
    }

    lua_pushinteger(L, port);
    lua_setglobal(L, "port");

    // Most scenarios aren't about progress; those that are use connect_raw
    lua_getglobal(L, "connect");
    lua_setglobal(L, "connect_raw");
    auto const script = std::string{prelude} + quiet_connect + s.lua;
    if (luaL_dostring(L, script.c_str()) != LUA_OK)
    {
        std::cerr << s.name << ": script error: " << lua_tostring(L, -1) << "\n";
        return false;
    }

    // run() returns once every operation has finished; the time limit only
    // keeps a hung scenario from hanging the test.
    io.run_for(std::chrono::seconds(15));
    bool const timed_out = !io.stopped();

    lua_getglobal(L, "events");
    std::string events;
    for (lua_Integer i = 1; lua_geti(L, -1, i) != LUA_TNIL; ++i)
    {
        if (i > 1)
            events += ',';
        events += lua_tostring(L, -1);
        lua_pop(L, 1);
    }
    lua_pop(L, 2);

    auto const failed = h.callback_failed();
    bool ok = !timed_out && !failed && events == s.expected_events && s.check(*seen);
    std::cout << (ok ? "PASS " : "FAIL ") << s.name << "  events=[" << events << "]"
              << (timed_out ? " (timed out)" : "") << (failed ? " (a callback failed)" : "") << "\n";
    if (!ok && events != s.expected_events)
    {
        std::cout << "     expected [" << s.expected_events << "]\n";
    }
    return ok;
}

// A connection closed from outside its own callback, here from another
// connection's MSG callback, must get no further events, even when its read
// completion is already queued. The server writes to both connections in one
// handler, so both reads complete in the same poll; whichever MSG callback
// runs first closes both.
auto close_with_completion_queued() -> bool
{
    Harness h;
    auto& io = h.io;
    auto const L = h.L;

    tcp::acceptor acceptor{io, {asio::ip::make_address("127.0.0.1"), 0}};
    std::vector<Sock> socks;
    asio::steady_timer delay{io};
    std::function<void()> accept_next = [&] {
        auto sock = std::make_shared<tcp::socket>(io);
        acceptor.async_accept(*sock, [&, sock](boost::system::error_code ec) {
            if (ec)
            {
                return;
            }
            socks.push_back(sock);
            if (socks.size() < 2)
            {
                accept_next();
                return;
            }
            // let both clients get CON and start reading first
            delay.expires_after(std::chrono::milliseconds(200));
            delay.async_wait([&](boost::system::error_code) {
                for (auto const& s : socks)
                {
                    boost::system::error_code ignored;
                    asio::write(*s, asio::buffer(std::string_view{"PING :x\r\n"}), ignored);
                }
                // loopback delivery isn't instant: give the kernel time to make
                // both client sockets readable before the next poll, so both
                // reads complete together
                std::this_thread::sleep_for(std::chrono::milliseconds(50));
            });
        });
    };
    accept_next();

    lua_pushinteger(L, acceptor.local_endpoint().port());
    lua_setglobal(L, "port");

    auto const script = std::string{prelude} + R"lua(
local conns = {}
local function handler(ev, a)
  if ev == 'MSG' then
    log('MSG')
    for _, c in ipairs(conns) do c:close() end
  elseif ev == 'END' then log('END:' .. tostring(a))
  end
end
conns[1] = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, handler)
conns[2] = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, handler)
)lua";
    if (luaL_dostring(L, script.c_str()) != LUA_OK)
    {
        std::cerr << "close with completion queued: script error: " << lua_tostring(L, -1) << "\n";
        return false;
    }

    io.run_for(std::chrono::seconds(15));
    bool const timed_out = !io.stopped();

    lua_getglobal(L, "events");
    std::string events;
    for (lua_Integer i = 1; lua_geti(L, -1, i) != LUA_TNIL; ++i)
    {
        if (i > 1)
            events += ',';
        events += lua_tostring(L, -1);
        lua_pop(L, 1);
    }
    lua_pop(L, 2);

    auto const expected = "MSG,END:nil,END:nil";
    auto const failed = h.callback_failed();
    bool const ok = !timed_out && !failed && events == expected;
    std::cout << (ok ? "PASS " : "FAIL ") << "close with a read completion queued  events=[" << events << "]"
              << (timed_out ? " (timed out)" : "") << (failed ? " (a callback failed)" : "") << "\n";
    if (!ok)
    {
        std::cout << "     expected [" << expected << "]\n";
    }
    return ok;
}

// Helpers for argument scripts: cert() is a certificate for key(), and
// other_key() is any other key
char const* const tls_prelude = R"lua(
local k = myopenssl.gen_pkey('EC', 'P-256')
function key() return k end
function other_key() return myopenssl.gen_pkey('EC', 'P-256') end
function cert()
  local x = myopenssl.new_x509()
  x:set_pubkey(k)
  x:sign(k)
  return x
end
)lua";

// Bad arguments must raise a Lua error before anything is started: a
// missing or unknown layer `type` among them, which must not be skipped.
auto check_arguments(char const* const args, char const* const expected_error, char const* const fn = "connect") -> bool
{
    Harness h;
    auto const L = h.L;

    auto const script = std::string{tls_prelude} + "local ok, err = pcall(" + fn + ", " + args
        + "); return ok, tostring(err)";
    if (luaL_dostring(L, script.c_str()) != LUA_OK)
    {
        std::cout << "FAIL arguments " << args << ": script error: " << lua_tostring(L, -1) << "\n";
        return false;
    }
    bool const raised = !lua_toboolean(L, -2);
    std::string const message = lua_tostring(L, -1);
    bool const ok = raised && message.find(expected_error) != std::string::npos;
    std::cout << (ok ? "PASS " : "FAIL ") << "arguments " << args << "  -> " << message << "\n";
    return ok;
}

#ifdef SNOWCONE_HAVE_KERNEL_SCTP
// connect({type = 'sctp'}) runs a session over SCTP, its base reported as
// sctp. Passes, saying so, where the kernel has no SCTP, unless
// SNOWCONE_REQUIRE_SCTP is set, as in CI.
auto check_sctp_session() -> bool
{
    Harness h;
    auto& io = h.io;
    auto const L = h.L;

    net::sctp::acceptor acceptor{io};
    boost::system::error_code ec;
    acceptor.open(net::sctp::v4(), ec);
    if (ec)
    {
        auto const required = std::getenv("SNOWCONE_REQUIRE_SCTP") != nullptr;
        std::cout << (required ? "FAIL" : "SKIP") << " sctp session: " << ec.message() << "\n";
        return not required;
    }
    acceptor.bind({asio::ip::make_address("127.0.0.1"), 0});
    acceptor.listen();

    net::sctp::socket server{io};
    acceptor.async_accept(server, [&](boost::system::error_code const accept_error) {
        if (accept_error) return;
        asio::async_write(server, asio::buffer(std::string_view{":srv PING :x\r\n"}),
            [&](boost::system::error_code, std::size_t) { server.close(); });
    });

    lua_pushinteger(L, acceptor.local_endpoint().port());
    lua_setglobal(L, "port");
    auto const script = std::string{prelude} + R"lua(
conn = connect({type = 'sctp', host = '127.0.0.1', port = port}, {}, function(ev, a, b, info)
  if ev == 'PROGRESS' then
    if a == 'done' then log('done:' .. info.type) end
  elseif ev == 'MSG' then log('MSG:' .. a.command)
  elseif ev == 'END' then log('END:' .. tostring(a))
  else log(ev) end
end)
)lua";
    if (luaL_dostring(L, script.c_str()) != LUA_OK)
    {
        std::cout << "FAIL sctp session: script error: " << lua_tostring(L, -1) << "\n";
        return false;
    }
    io.run_for(std::chrono::seconds(15));

    lua_getglobal(L, "events");
    std::string events;
    for (lua_Integer i = 1; lua_geti(L, -1, i) != LUA_TNIL; ++i)
    {
        if (i > 1) events += ',';
        events += lua_tostring(L, -1);
        lua_pop(L, 1);
    }
    lua_pop(L, 2);
    auto const expected = "done:sctp,CON,MSG:PING,END:connection closed";
    bool const ok = events == expected && not h.callback_failed();
    std::cout << (ok ? "PASS " : "FAIL ") << "sctp session  events=[" << events << "]\n";
    return ok;
}
#endif

// Arguments that must not raise. The connection is never run.
auto check_accepted(char const* const args) -> bool
{
    Harness h;
    auto const L = h.L;

    auto const script = std::string{tls_prelude} + "local ok, err = pcall(connect, " + args
        + "); if ok then err:close() end; return ok, tostring(err)";
    if (luaL_dostring(L, script.c_str()) != LUA_OK)
    {
        std::cout << "FAIL accepted " << args << ": script error: " << lua_tostring(L, -1) << "\n";
        return false;
    }
    bool const ok = lua_toboolean(L, -2);
    std::cout << (ok ? "PASS " : "FAIL ") << "accepted " << args << "  -> " << lua_tostring(L, -1) << "\n";
    return ok;
}

} // namespace

int main()
{
    auto const any = [](Observed const&) { return true; };
    bool ok = true;

    ok &= run({
        "messages then peer closes",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a, b)
  if ev == 'MSG' then log('MSG:' .. a.command) else log(ev .. (ev == 'END' and (':' .. tostring(a)) or '')) end
end)
)lua",
        [](Sock sock, auto) {
            write_then(sock, "PING :a\r\nPING :b\r\n", [sock] { sock->close(); });
        },
        "CON,MSG:PING,MSG:PING,END:connection closed",
        any,
    });

    ok &= run({
        "local_address is connected from",
        R"lua(
conn = connect_raw({type = 'tcp', host = '127.0.0.1', port = port, local_address = '127.0.0.1'}, {}, function(ev, a, b)
  if ev == 'PROGRESS' and a == 'start' then log((b:gsub(':%d+', '')))
  elseif ev == 'CON' then log('CON'); conn:close()
  elseif ev == 'END' then log('END:' .. tostring(a)) end
end)
)lua",
        [](Sock sock, auto seen) { read_until_end(sock, seen); },
        "connecting to 127.0.0.1 from 127.0.0.1,CON,END:nil",
        any,
    });

    ok &= run({
        "close inside CON gets a clean end",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'CON' then log('CON'); conn:close()
  elseif ev == 'END' then log('END:' .. tostring(a))
  else log(ev) end
end)
)lua",
        [](Sock sock, auto seen) { read_until_end(sock, seen); },
        "CON,END:nil",
        [](Observed const& o) { return o.server_saw_end; },
    });

    ok &= run({
        "close inside MSG drops the rest of the batch",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'MSG' then log('MSG'); conn:close()
  elseif ev == 'END' then log('END:' .. tostring(a))
  else log(ev) end
end)
)lua",
        [](Sock sock, auto seen) {
            write_then(sock, "PING :a\r\nPING :b\r\nPING :c\r\n", [sock, seen] { read_until_end(sock, seen); });
        },
        "CON,MSG,END:nil",
        [](Observed const& o) { return o.server_saw_end; },
    });

    ok &= run({
        "connection is closed when a session ends with a write in flight",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'CON' then
    log('CON')
    conn:send(string.rep('A', 4 * 1024 * 1024)) -- more than the socket buffers hold
  elseif ev == 'END' then
    log('END:' .. tostring(a))
    conn:send('LATE\r\n')   -- must not reach the server
  else log(ev) end
end)
)lua",
        [](Sock sock, auto seen) {
            // an endless line fills the client's line buffer and ends the session
            write_then(sock, std::string(140'000, 'y'), [sock, seen] { read_until_end(sock, seen); });
        },
        "CON,END:line buffer full",
        [](Observed const& o) {
            return o.server_saw_end && o.received.find("LATE") == std::string::npos;
        },
    });

    ok &= run({
        "a full send queue ends the session with why",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'CON' then
    log('CON')
    -- queued faster than any server reads: past the limit within this callback
    local line = string.rep('A', 1022) .. '\r\n'
    for _ = 1, 8 * 1024 do
      local ok, why = conn:send(line)
      if not ok then log('send:' .. why); break end
    end
    log('then:' .. tostring(select(2, conn:send('LATE\r\n'))))
  elseif ev == 'END' then log('END:' .. tostring(a))
  else log(ev) end
end)
)lua",
        [](Sock, auto) {}, // accepts, and never reads
        "CON,send:send queue full: the server isn't reading,then:connection closed,"
        "END:send queue full: the server isn't reading",
        any,
    });

    ok &= run({
        "a NUL in a line ends the session",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'END' then log('END:' .. tostring(a)) else log(ev) end
end)
)lua",
        [](Sock sock, auto seen) {
            write_then(sock, std::string{"PING :a\r\nPRIVMSG #a :before\0after\r\n", 35}, [sock, seen] { read_until_end(sock, seen); });
        },
        "CON,MSG,END:NUL in a line", // after the message before it
        [](Observed const& o) { return o.server_saw_end; },
    });

    ok &= run({
        "a line starting with NUL ends the session",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'END' then log('END:' .. tostring(a)) else log(ev) end
end)
)lua",
        [](Sock sock, auto seen) {
            write_then(sock, std::string{"\0PRIVMSG #a :hidden\r\n", 21}, [sock, seen] { read_until_end(sock, seen); });
        },
        "CON,END:NUL in a line",
        [](Observed const& o) { return o.server_saw_end; },
    });

    ok &= run({
        "handle methods report a locally closed connection",
        R"lua(
local function try(name, ...)
  local ok, err = ...
  log(name .. ':' .. tostring(ok) .. (err and (':' .. err) or ''))
end
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'CON' then
    try('send', conn:send('x\r\n'))
    try('close', conn:close())
    try('send', conn:send('y\r\n'))
    try('close', conn:close())
  elseif ev == 'END' then log('END:' .. tostring(a))
  else log(ev) end
end)
)lua",
        [](Sock sock, auto seen) { read_until_end(sock, seen); },
        "send:true,close:true,send:nil:connection closed,close:nil:connection closed,END:nil",
        [](Observed const& o) { return o.received.find('y') == std::string::npos; },
    });

    ok &= run({
        "send after the server ends the session reports it closed",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  if ev == 'END' then
    local ok, err = conn:send('LATE\r\n')
    log('END,send:' .. tostring(ok) .. ':' .. tostring(err))
  else log(ev) end
end)
)lua",
        [](Sock sock, auto) { sock->close(); },
        "CON,END,send:nil:connection closed",
        any,
    });

    ok &= run({
        "progress names each layer, after connect returns",
        R"lua(
conn = connect_raw({type = 'tcp', host = '127.0.0.1', port = port}, {{type = 'socks5', host = 'irc.example', port = 6667}}, function(ev, a, b)
  assert(conn, 'called back before connect returned')
  if ev == 'PROGRESS' then log(a .. ':' .. (b:gsub(':' .. port .. '$', ':PORT')))
  else log(ev .. ':' .. tostring(a)) end
end)
)lua",
        [](Sock sock, auto) { read_then_refuse_socks(sock); },
        "start:connecting to 127.0.0.1:PORT,done:TCP connected to 127.0.0.1:PORT,"
        "start:SOCKS5 proxy to irc.example:6667,"
        "END:SOCKS5 proxy to irc.example:6667: server rejected authentication methods",
        any,
    });

    // The proxy grants only a request for an IPv4 address, so a name it
    // was sent would fail; the target the client resolved reaches Lua
    ok &= run({
        "resolve = 'client' sends the proxy an address and reports it",
        R"lua(
conn = connect_raw({type = 'tcp', host = '127.0.0.1', port = port},
  {{type = 'socks5', host = 'localhost', port = 6667, resolve = 'client'}},
  function(ev, a, b, info)
    if ev == 'PROGRESS' then
      if a == 'done' and info.type == 'socks5' then log('target:' .. tostring(info.target)) end
    else log(ev) end
  end)
)lua",
        [](Sock sock, auto) {
            auto hello = std::make_shared<std::array<char, 3>>();
            asio::async_read(*sock, asio::buffer(*hello), [sock, hello](boost::system::error_code, std::size_t) {
                write_then(sock, std::string{"\x05\x00", 2}, [sock] {
                    auto request = std::make_shared<std::array<unsigned char, 10>>();
                    asio::async_read(*sock, asio::buffer(*request), [sock, request](boost::system::error_code, std::size_t) {
                        auto const granted = (*request)[3] == 1; // ATYP: IPv4 address
                        auto const reply = std::string{granted ? "\x05\x00" : "\x05\x01", 2}
                            + std::string{"\x00\x01\x00\x00\x00\x00\x00\x00", 8};
                        write_then(sock, reply, [sock] { sock->close(); });
                    });
                });
            });
        },
        "target:127.0.0.1:6667,CON,END",
        any,
    });

    // A timer runs inside the event loop, where a session could start at once
    ok &= run({
        "no callback before connect returns, inside the event loop",
        R"lua(
local timer = newtimer()
timer:start(0, function()
  local conn
  conn = connect_raw({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev)
    if ev == 'PROGRESS' then log(conn and 'handle' or 'no handle'); conn:close() else log(ev) end
  end)
end)
)lua",
        nullptr,
        "handle,END",
        any,
    });

    // The server never answers, so the SOCKS layer is under way at the close
    ok &= run({
        "close from outside while a layer connects",
        R"lua(
local timer = newtimer()
conn = connect_raw({type = 'tcp', host = '127.0.0.1', port = port}, {{type = 'socks5', host = 'h', port = 1}}, function(ev, a, b)
  log(ev .. ':' .. tostring(a))
  if a == 'start' and b:find 'SOCKS' then timer:start(50, function() conn:close() end) end
end)
)lua",
        [](Sock sock, auto seen) { read_until_end(sock, seen); },
        "PROGRESS:start,PROGRESS:done,PROGRESS:start,END:nil",
        [](Observed const& o) { return o.server_saw_end; },
    });

    for (auto const step : {"start", "done"})
    {
        auto const at_start = step == std::string_view{"start"};
        // Closed at the start, nothing connects and there is no server side
        auto server = [](Sock sock, auto seen) { read_until_end(sock, seen); };
        auto const lua = std::string{"local last = '"} + step + R"lua('
conn = connect_raw({type = 'tcp', host = '127.0.0.1', port = port}, {}, function(ev, a)
  log(ev == 'CON' and ev or ev .. ':' .. tostring(a))
  if a == last then conn:close() end
end)
)lua";
        ok &= run({
            "close inside PROGRESS gets a clean end",
            lua.c_str(),
            at_start ? decltype(Scenario::server){} : server,
            at_start ? "PROGRESS:start,END:nil" : "PROGRESS:start,PROGRESS:done,END:nil",
            any,
        });
    }

    ok &= close_with_completion_queued();

    ok &= run({
        "valid layer table is accepted",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {{type = 'socks5', host = 'proxy.invalid', port = 1080}}, function(ev)
  log(ev)
end)
)lua",
        [](Sock sock, auto) { sock->close(); },
        "END",
        any,
    });

    // A websocket layer's Host defaults to the host and port it runs over.
    // The server records the Host and target, then the client's reply.
    ok &= run({
        "websocket carries lines as messages",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {{type = 'websocket', path = '/irc'}}, function(ev, a)
  if ev == 'CON' then log('CON')
  elseif ev == 'MSG' then log('MSG:' .. a.command .. ':' .. a[1]); conn:send('PONG :' .. a[1] .. '\r\n')
  else log('END:' .. a:match('code %d+')) end
end)
)lua",
        [](Sock sock, auto seen) {
            namespace beast = boost::beast;
            namespace ws = beast::websocket;
            asio::co_spawn(sock->get_executor(), [sock, seen]() -> asio::awaitable<void> {
                beast::flat_buffer buffer;
                beast::http::request<beast::http::empty_body> request;
                co_await beast::http::async_read(*sock, buffer, request, asio::use_awaitable);
                seen->received = std::string{request[beast::http::field::host]} + " " + std::string{request.target()};

                ws::stream<tcp::socket> stream{std::move(*sock)};
                stream.set_option(ws::stream_base::decorator([](ws::response_type& response) {
                    response.set(beast::http::field::sec_websocket_protocol, "binary.ircv3.net");
                }));
                co_await stream.async_accept(request, asio::use_awaitable);
                stream.binary(true);
                co_await stream.async_write(asio::buffer("PING :a", 7), asio::use_awaitable);

                beast::flat_buffer message;
                co_await stream.async_read(message, asio::use_awaitable);
                seen->received += " " + beast::buffers_to_string(message.data());
                co_await stream.async_close(ws::close_code::normal, asio::use_awaitable);
            }, asio::detached);
        },
        "CON,MSG:PING:a,END:code 1000",
        [](Observed const& o) {
            return o.received.starts_with("127.0.0.1:") && o.received.ends_with(" /irc PONG :a");
        },
    });

    ok &= run({
        "a websocket message holding a line break ends the session",
        R"lua(
conn = connect({type = 'tcp', host = '127.0.0.1', port = port}, {{type = 'websocket', path = '/irc'}}, function(ev, a)
  if ev == 'END' then log('END:' .. tostring(a)) else log(ev) end
end)
)lua",
        [](Sock sock, auto seen) {
            namespace beast = boost::beast;
            namespace ws = beast::websocket;
            asio::co_spawn(sock->get_executor(), [sock, seen]() -> asio::awaitable<void> {
                beast::flat_buffer buffer;
                beast::http::request<beast::http::empty_body> request;
                co_await beast::http::async_read(*sock, buffer, request, asio::use_awaitable);
                ws::stream<tcp::socket> stream{std::move(*sock)};
                stream.set_option(ws::stream_base::decorator([](ws::response_type& response) {
                    response.set(beast::http::field::sec_websocket_protocol, "binary.ircv3.net");
                }));
                co_await stream.async_accept(request, asio::use_awaitable);
                stream.binary(true);
                co_await stream.async_write(asio::buffer("PING :a\nPING :b", 15), asio::use_awaitable);
                beast::flat_buffer message;
                auto [ec, n] = co_await stream.async_read(message, asio::as_tuple(asio::use_awaitable));
                seen->server_saw_end = true;
            }, asio::detached);
        },
        "CON,END:WebSocket message holding a line break",
        [](Observed const& o) { return o.server_saw_end; },
    });

    auto const cb = "function() end";
    std::string const tcp = "{type = 'tcp', host = 'host', port = 6667}";
    std::string const local = "{type = 'unix', path = '/run/irc.sock'}";
    auto const args = [&](std::string layers, std::optional<std::string> socket = {}) {
        return socket.value_or(tcp) + ", " + layers + ", " + cb;
    };
    ok &= check_arguments(args("{ {} }").c_str(), "missing or non-string 'type'");
    ok &= check_arguments(args("{ {type = 7} }").c_str(), "missing or non-string 'type'");
    ok &= check_arguments(args("{ {type = 'tsl'} }").c_str(), "unknown type 'tsl'");
    ok &= check_arguments(args("{ 'tls' }").c_str(), "must be a table");
    ok &= check_arguments(args("nil").c_str(), "table expected");
    ok &= check_arguments(args("{}", "'host:6667'").c_str(), "table expected");
#ifdef SNOWCONE_HAVE_KERNEL_SCTP
    ok &= check_sctp_session();
#endif
    ok &= check_arguments(args("{}", "{}").c_str(), "'type' must be \"tcp\", \"sctp\" or \"unix\"");
    ok &= check_arguments(args("{}", "{host = 'host', port = 6667}").c_str(), "'type' must be \"tcp\", \"sctp\" or \"unix\"");
    ok &= check_arguments(args("{}", "{type = 'udp', host = 'host', port = 6667}").c_str(), "'type' must be \"tcp\", \"sctp\" or \"unix\"");
    ok &= check_arguments(args("{}", "{type = 'TCP', host = 'host', port = 6667}").c_str(), "'type' must be \"tcp\", \"sctp\" or \"unix\"");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host'}").c_str(), "'port' must be an integer from 1 to 65535");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 0}").c_str(), "'port' must be an integer from 1 to 65535");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 70000}").c_str(), "'port' must be an integer from 1 to 65535");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 6667.5}").c_str(), "'port' must be an integer from 1 to 65535");
    ok &= check_arguments(args("{}", "{type = 'tcp', port = 6667}").c_str(), "'host' must be a non-empty string");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = '', port = 6667}").c_str(), "'host' must be a non-empty string");
    ok &= check_arguments(args("{}", "{type = 'tcp', path = '/run/irc.sock'}").c_str(), "a socket of type tcp takes no 'path'");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 6667, path = '/run/irc.sock'}").c_str(), "a socket of type tcp takes no 'path'");
    ok &= check_arguments(args("{}", "{type = 'sctp', host = 'host', port = 6667, path = '/run/irc.sock'}").c_str(), "a socket of type sctp takes no 'path'");
    ok &= check_arguments(args("{}", "{type = 'sctp', host = 'host'}").c_str(), "'port' must be an integer from 1 to 65535");
    ok &= check_accepted(args("{}", "{type = 'sctp', host = 'host', port = 6667}").c_str());
    ok &= check_accepted(args("{}", "{type = 'tcp', host = 'host', port = 6667, local_address = '127.0.0.1'}").c_str());
    ok &= check_accepted(args("{}", "{type = 'tcp', host = 'host', port = 6667, local_address = '::1'}").c_str());
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 6667, local_address = 'localhost'}").c_str(), "'local_address' must be an IP address");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 6667, local_address = ''}").c_str(), "'local_address' must be an IP address");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 6667, local_address = '127.0.0.1\\0'}").c_str(), "'local_address' must be an IP address");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'host', port = 6667, local_address = 7}").c_str(), "'local_address' must be an IP address");
    ok &= check_arguments(args("{}", "{type = 'unix', path = '/run/irc.sock', local_address = '127.0.0.1'}").c_str(), "a socket of type unix takes no 'local_address'");
    ok &= check_arguments(args("{}", "{type = 'unix'}").c_str(), "'path' must be a non-empty string");
    ok &= check_arguments(args("{}", "{type = 'unix', path = ''}").c_str(), "'path' must be a non-empty string");
    ok &= check_arguments(args("{}", "{type = 'unix', path = 7}").c_str(), "'path' must be a non-empty string");
    ok &= check_arguments(args("{}", "{type = 'unix', path = '/run/irc.sock', host = 'h'}").c_str(), "a socket of type unix takes no 'host' or 'port'");
    ok &= check_arguments(args("{}", "{type = 'unix', path = '/run/irc.sock', port = 6667}").c_str(), "a socket of type unix takes no 'host' or 'port'");
    ok &= check_arguments(args("{}", "setmetatable({}, {__index = {type = 'tcp', host = 'h', port = 6667}})").c_str(), "'type' must be \"tcp\", \"sctp\" or \"unix\"");
    ok &= check_arguments(args("{ {type = 'socks5', host = 'h'} }").c_str(), "'port' must be an integer");
    ok &= check_arguments(args("{ {type = 'socks5', host = 'h', port = 0} }").c_str(), "'port' must be an integer");
    ok &= check_arguments(args("{ {type = 'http', host = 'h', port = 65536} }").c_str(), "'port' must be an integer");
    ok &= check_arguments(args("{ {type = 'socks5', port = 1080} }").c_str(), "'host' must be a string");
    ok &= check_arguments(args("{ {type = 'socks5', host = 'h', port = 1080, username = 'u'} }").c_str(), "'username' and 'password' must be given together");
    ok &= check_arguments(args("{ {type = 'http', host = 'h', port = 8080, password = 'p'} }").c_str(), "'username' and 'password' must be given together");
    ok &= check_arguments(args("{ {type = 'socks5', host = 'h', port = 1080, username = 'u', password = 7} }").c_str(), "'password' must be a string");
    // Hosts and types reach C APIs, so a NUL is refused instead of truncating
    ok &= check_arguments(args("{ {type = 'tls\\0junk'} }").c_str(), "missing or non-string 'type'");
    ok &= check_arguments(args("{ {type = 'socks5', host = 'h\\0x', port = 1080} }").c_str(), "'host' must be a non-empty string");
    // An http proxy's host goes into the request, and a tls layer checks the
    // certificate for it
    ok &= check_arguments(args("{ {type = 'http', host = 'h\\r\\nX: y', port = 1} }").c_str(), "'host' must be a non-empty string");
    ok &= check_arguments(args("{ {type = 'socks5', host = '', port = 1}, {type = 'tls'} }").c_str(), "'host' must be a non-empty string");
    ok &= check_arguments(args("{}", "{type = 'tcp', host = 'irc.example\\0x', port = 6667}").c_str(), "'host' must be a non-empty string without NUL bytes");
    ok &= check_arguments(args("{}", "{type = 'unix', path = '/run/irc\\0x'}").c_str(), "'path' must be a non-empty string without NUL bytes");
    // Credentials are sent with their lengths, so they may hold any bytes
    ok &= check_accepted(args("{ {type = 'socks5', host = 'h', port = 1, username = 'u\\0v', password = 'p\\0q'} }").c_str());
    ok &= check_arguments(args("{ {type = 'tls', sni = 5} }").c_str(), "'sni' must be a string");
    ok &= check_arguments(args("{ {type = 'tls', verify = {}} }").c_str(), "'verify' must be a string");
    ok &= check_arguments(args("{ {type = 'tls', alpn = 'irc'} }").c_str(), "'alpn' must be a list of protocol names");
    ok &= check_arguments(args("{ {type = 'tls', alpn = {''}} }").c_str(), "'alpn' must be a list of protocol names");
    ok &= check_arguments(args("{ {type = 'tls', alpn = {string.rep('x', 256)}} }").c_str(), "'alpn' must be a list of protocol names");
    ok &= check_arguments(args("{ {type = 'tls', alpn = {irc = true}} }").c_str(), "'alpn' must be a list of protocol names");
    ok &= check_arguments(args("{ {type = 'tls', alpn = {'irc', 7}} }").c_str(), "'alpn' must be a list of protocol names");
    ok &= check_accepted(args("{ {type = 'tls', alpn = {'irc', string.rep('x', 255)}} }").c_str());
    ok &= check_accepted(args("{ {type = 'tls', alpn = {}} }").c_str());
    // Client certificates: cert() is signed by key(), and other_key() isn't
    auto const tls_with = [&](std::string fields) {
        return args("{ {type = 'tls', " + fields + "} }");
    };
    ok &= check_arguments(tls_with("client_cert = cert()").c_str(), "must be given together");
    ok &= check_arguments(tls_with("client_key = key()").c_str(), "must be given together");
    ok &= check_arguments(tls_with("client_cert = cert(), client_key = other_key()").c_str(), "does not match");
    ok &= check_arguments(tls_with("client_cert = {}, client_key = key()").c_str(), "'client_cert' must be an open x509");
    ok &= check_arguments(tls_with("client_cert = cert(), client_key = 'pem'").c_str(), "'client_key' must be an open pkey");
    ok &= check_arguments(
        "{type = 'tcp', host = 'host', port = 6667}, (function() local c = cert(); getmetatable(c).__close(c); return { {type = 'tls', client_cert = c, client_key = key()} } end)(), function() end",
        "'client_cert' must be an open x509");
    ok &= check_accepted(tls_with("client_cert = cert(), client_key = key()").c_str());
    ok &= check_arguments(args("{ {type = 'tls', verify = 'a\\0b'} }").c_str(), "without NUL bytes");
    ok &= check_arguments(args("{ {type = 'tls', sni = 'a\\0b'} }").c_str(), "without NUL bytes");
    ok &= check_arguments(args("{ {type = 'tls'} }", local).c_str(), "requires 'verify'");
    ok &= check_arguments(args("{ {type = 'tls', sni = 'irc.example'} }", local).c_str(), "requires 'verify'");
    ok &= check_accepted(args("{ {type = 'tls', verify = ''} }", local).c_str());
    ok &= check_accepted(args("{ {type = 'tls', verify = 'irc.example'} }", local).c_str());
    ok &= check_accepted(args("{ {type = 'socks5', host = 'h', port = 1}, {type = 'tls'} }", local).c_str());
    ok &= check_accepted(args("{ {type = 'socks5', host = 'h', port = 1, username = 'u', password = 'p'} }").c_str());
    // SOCKS4 has no credentials, so they are refused rather than ignored
    ok &= check_accepted(args("{ {type = 'socks4', host = 'h', port = 1}, {type = 'tls'} }", local).c_str());
    ok &= check_arguments(args("{ {type = 'socks4', host = 'h', port = 1, username = 'u'} }").c_str(), "socks4 takes no 'username' or 'password'");
    ok &= check_arguments(args("{ {type = 'socks4', host = 'h', port = 1, password = 'p'} }").c_str(), "socks4 takes no 'username' or 'password'");
    ok &= check_arguments(args("{ {type = 'socks4', port = 1} }").c_str(), "'host' must be a string");
    // Where a proxy's target is resolved
    ok &= check_accepted(args("{ {type = 'socks4', host = 'h', port = 1, resolve = 'client'} }").c_str());
    ok &= check_accepted(args("{ {type = 'socks5', host = 'h', port = 1, resolve = 'proxy'} }").c_str());
    ok &= check_accepted(args("{ {type = 'http', host = 'h', port = 1, resolve = 'client'} }").c_str());
    ok &= check_arguments(args("{ {type = 'socks5', host = 'h', port = 1, resolve = 'local'} }").c_str(), "'resolve' must be \"proxy\" or \"client\"");
    ok &= check_arguments(args("{ {type = 'http', host = 'h', port = 1, resolve = true} }").c_str(), "'resolve' must be \"proxy\" or \"client\"");
    // WebSocket fields go into the HTTP request, so they can't break out of it
    ok &= check_accepted(args("{ {type = 'tls'}, {type = 'websocket'} }").c_str());
    ok &= check_accepted(args("{ {type = 'websocket', host = 'h:80', path = '/irc?x=1', origin = 'https://h'} }").c_str());
    ok &= check_arguments(args("{ {type = 'websocket', path = 'irc'} }").c_str(), "'path' must be a string starting with '/'");
    ok &= check_arguments(args("{ {type = 'websocket', path = '/a b'} }").c_str(), "'path' must be a string starting with '/'");
    ok &= check_arguments(args("{ {type = 'websocket', host = 'h\\r\\nX: y'} }").c_str(), "'host' must be a non-empty string");
    ok &= check_arguments(args("{ {type = 'websocket', host = ''} }").c_str(), "'host' must be a non-empty string");
    ok &= check_arguments(args("{ {type = 'websocket', origin = {}} }").c_str(), "'origin' must be a non-empty string");
    ok &= check_arguments(args("{ {type = 'websocket'} }", local).c_str(), "requires 'host'");
    ok &= check_arguments(args("{ {type = 'websocket'}, {type = 'tls'} }").c_str(), "layer 2: no layer can follow a websocket layer");
    ok &= check_accepted(args("{ {type = 'websocket', subprotocols = {}} }").c_str());
    ok &= check_accepted(args("{ {type = 'websocket', subprotocols = {'text.ircv3.net', 'binary.ircv3.net'}} }").c_str());
    ok &= check_arguments(args("{ {type = 'websocket', subprotocols = {'irc'}} }").c_str(), "'subprotocols' must be a list");
    ok &= check_arguments(args("{ {type = 'websocket', subprotocols = 'text.ircv3.net'} }").c_str(), "'subprotocols' must be a list");
    ok &= check_arguments(args("{ {type = 'websocket', subprotocols = {x = 'text.ircv3.net'}} }").c_str(), "'subprotocols' must be a list");
    ok &= check_arguments(args("{ {type = 'websocket'}, {type = 'websocket'} }").c_str(), "layer 2: no layer can follow a websocket layer");
    ok &= check_accepted(args("{ {type = 'websocket', host = 'localhost'} }", local).c_str());
    ok &= check_accepted(args("{ {type = 'socks5', host = 'h', port = 1}, {type = 'websocket'} }", local).c_str());

    // snowcone.execute
    ok &= run({
        "execute reports exit status and output",
        R"lua(
execute('/bin/sh', {'-c', 'echo out; echo err >&2; exit 3'}, function(code, out, err)
  log(code .. ':' .. (out:gsub('\n', '')) .. ':' .. (err:gsub('\n', '')))
end)
)lua",
        nullptr,
        "3:out:err",
        any,
    });
    ok &= check_arguments("'/bin/true', 5, function() end", "table expected", "execute");
    ok &= check_arguments("'/bin/true', {'a', {}}, function() end", "argument 2 is a table, not a string", "execute");
    ok &= check_arguments("'/bin/true', {'a', true}, function() end", "argument 2 is a boolean, not a string", "execute");
    ok &= check_arguments(
        "'/bin/true', {setmetatable({}, {__tostring = function() return 'x' end})}, function() end",
        "argument 1 is a table, not a string", "execute");
    ok &= check_arguments(
        "'/bin/true', (function() local t = {} for i = 1, 65537 do t[i] = 'x' end return t end)(), function() end",
        "too many arguments", "execute");
    ok &= run({
        "execute returns a handle and converts numbers, ignoring __len",
        R"lua(
local args = setmetatable({1, 'x'}, {__len = function() return 0 end})
log(type(execute('/bin/echo', args, function(code, out)
  log(code .. ':' .. (out:gsub('\n', '')))
end)))
)lua",
        nullptr,
        "userdata,0:1 x",
        any,
    });

    // snowcone.newtimer: an enormous delay must not overflow the clock
    // arithmetic, and a negative one fires immediately
    ok &= run({
        "timer delays are clamped",
        R"lua(
local never = newtimer()
never:start(math.maxinteger, function() log('never') end)
never:cancel()
local huge = newtimer()
huge:start(math.maxinteger, function() log('never') end)
huge:cancel()
local now = newtimer()
now:start(-5, function() log('fired') end)
)lua",
        nullptr,
        "fired",
        any,
    });

    // A wait whose success completion is already queued, when a
    // callback that runs first cancels or restarts that timer. Timers that
    // expire together complete in the same poll.
    ok &= run({
        "cancel after the completion is queued",
        R"lua(
local a, b = newtimer(), newtimer()
a:start(0, function() log('a') b:cancel() end)
b:start(0, function() log('b') end)
)lua",
        nullptr,
        "a",
        any,
    });
    ok &= run({
        "restart after the completion is queued",
        R"lua(
local a, b = newtimer(), newtimer()
a:start(0, function()
  log('a')
  b:start(100, function() log('b2') end)
  a:start(20, function() log('a2') end)
end)
b:start(0, function() log('b1') end)
)lua",
        nullptr,
        "a,a2,b2",
        any,
    });
    // A collected timer's queued completion must not run anything, even if
    // a new timer reuses its memory
    ok &= run({
        "collect after the completion is queued",
        R"lua(
local a = newtimer()
b, cs = newtimer(), {}
a:start(0, function()
  log('a')
  b = nil
  collectgarbage()
  collectgarbage()
  local fired = 0
  for i = 1, 100 do
    cs[i] = newtimer()
    cs[i]:start(100, function()
      fired = fired + 1
      if fired == 100 then log('c') end
    end)
  end
end)
b:start(0, function() log('b') end)
)lua",
        nullptr,
        "a,c",
        any,
    });

    // A wait started from a coroutine fires on the main thread after
    // that coroutine is gone
    ok &= run({
        "timer started from a collected coroutine",
        R"lua(
local t = newtimer()
coroutine.wrap(function()
  t:start(20, function() log(tostring(select(2, coroutine.running()))) end)
end)()
collectgarbage()
collectgarbage()
)lua",
        nullptr,
        "true",
        any,
    });

    // The metatable is hidden, and a timer reached after its
    // finalizer ran (here resurrected by another finalizer) is inert
    ok &= run({
        "finalized timer",
        R"lua(
log(tostring(getmetatable(newtimer())))
do
  local t = newtimer()
  t:start(0, function() log('fired') end)
  setmetatable({}, {__gc = function() kept = t end})
end
collectgarbage()
collectgarbage()
kept:cancel()
kept:cancel()
local ok, err = pcall(kept.start, kept, 0, function() log('restarted') end)
log(tostring(ok) .. ':' .. err)
)lua",
        nullptr,
        "false,false:start: timer is finalized",
        any,
    });

    std::cout << (ok ? "all passed\n" : "FAILURES\n");
    return ok ? 0 : 1;
}
