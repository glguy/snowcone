# set(CMAKE_CXX_CLANG_TIDY /usr/local/opt/llvm/bin/clang-tidy -checks=-*,readability-*)
# Connections: TCP with happy eyeballs, TLS, SOCKS5, HTTP CONNECT and
# WebSocket; and a small HTTP server
add_library(snowcone_net STATIC
    net/connection.cpp net/describe.cpp net/errors.cpp net/happy_eyeballs.cpp
    net/http_server.cpp net/httpconnect.cpp net/linebuffer.cpp net/sctp.cpp net/socks.cpp net/stream.cpp
    net/tls.cpp net/websocket.cpp)
target_include_directories(snowcone_net PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(snowcone_net PUBLIC ${BOOST_TARGETS} OpenSSL::SSL base64 utf8)

# SCTP over the Linux kernel's sockets (net/sctp.hpp), from its own header:
# no libsctp is needed. Whether the running kernel has SCTP is found out
# when a socket is opened.
# The headers must be Linux 5.0's or later, which have SCTP_EVENT and
# SCTP_FUTURE_ASSOC.
include(CheckSymbolExists)
check_symbol_exists(SCTP_FUTURE_ASSOC "sys/socket.h;netinet/in.h;linux/sctp.h" HAVE_LINUX_SCTP_5_0)
if(HAVE_LINUX_SCTP_5_0)
    target_compile_definitions(snowcone_net PUBLIC SNOWCONE_HAVE_KERNEL_SCTP)
endif()
set(SNOWCONE_HAVE_KERNEL_SCTP ${HAVE_LINUX_SCTP_5_0} PARENT_SCOPE)

# The snowcone table's asynchronous bindings: IRC sessions, processes,
# timers, DNS lookups and the HTTP server; and the module every event goes
# to. They need only an io_context registered with runtime.hpp, so a test
# can run them without an App.
add_library(snowcone_bindings STATIC
    irc/session.cpp irc/message.cpp irc/layers.cpp
    process.cpp timer.cpp dnslookup.cpp httpd.cpp module.cpp runtime.cpp safecall.cpp)
target_link_libraries(snowcone_bindings PUBLIC
    snowcone_net luahelpers ircmsg myopenssl)

# A spawned child closes every descriptor but 0-2 with this file action,
# where there's no POSIX_SPAWN_CLOEXEC_DEFAULT (glibc 2.34, FreeBSD 13.1)
include(CheckSymbolExists)
set(CMAKE_REQUIRED_DEFINITIONS -D_GNU_SOURCE)
check_symbol_exists(posix_spawn_file_actions_addclosefrom_np spawn.h HAVE_POSIX_SPAWN_ADDCLOSEFROM)
unset(CMAKE_REQUIRED_DEFINITIONS)
if(HAVE_POSIX_SPAWN_ADDCLOSEFROM)
    target_compile_definitions(snowcone_bindings PRIVATE HAVE_POSIX_SPAWN_ADDCLOSEFROM)
endif()

# The full-screen terminal: curses mode, and its input as events for the
# module (module.hpp)
add_library(snowcone_terminal STATIC
    terminal/bracketed_paste.cpp terminal/terminal.cpp)
target_link_libraries(snowcone_terminal PUBLIC
    snowcone_bindings PkgConfig::NCURSESW myncurses)

add_executable(snowcone
    main.cpp app.cpp applib.cpp)
target_link_libraries(snowcone PRIVATE
    snowcone_terminal snowcone_bindings luahelpers PkgConfig::NCURSESW
    myncurses mybase64 myopenssl mytoml)
configure_file(config.hpp.in config.hpp @ONLY)
target_include_directories(snowcone PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")

if(GEOIP_FOUND)
target_link_libraries(snowcone PRIVATE mygeoip)
endif()

if(LIBIDN_FOUND)
target_link_libraries(snowcone PRIVATE mystringprep)
endif()

if(HUNSPELL_FOUND)
target_link_libraries(snowcone PRIVATE myhunspell)
endif()

install(TARGETS snowcone DESTINATION "${CMAKE_INSTALL_BINDIR}")
