# set(CMAKE_CXX_CLANG_TIDY /usr/local/opt/llvm/bin/clang-tidy -checks=-*,readability-*)
# Connections: TCP with happy eyeballs, TLS, SOCKS5, HTTP CONNECT and WebSocket
add_library(snowcone_net STATIC
    net/connection.cpp net/errors.cpp net/happy_eyeballs.cpp net/httpconnect.cpp
    net/linebuffer.cpp net/socks.cpp net/stream.cpp net/websocket.cpp)
target_include_directories(snowcone_net PUBLIC net)
target_link_libraries(snowcone_net PUBLIC ${BOOST_TARGETS} OpenSSL::SSL base64)

# The snowcone table's asynchronous bindings: IRC sessions, processes,
# timers, DNS lookups and the HTTP server. They need only an io_context
# registered with runtime.hpp, so a test can run them without an App.
add_library(snowcone_bindings STATIC
    irc/session.cpp irc/message.cpp layers.cpp
    process.cpp timer.cpp dnslookup.cpp httpd.cpp runtime.cpp safecall.cpp)
target_include_directories(snowcone_bindings PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(snowcone_bindings PUBLIC
    snowcone_net luahelpers ircmsg myopenssl)

add_executable(snowcone
    main.cpp app.cpp applib.cpp bracketed_paste.cpp terminal.cpp)
target_link_libraries(snowcone PRIVATE
    snowcone_bindings luahelpers PkgConfig::NCURSESW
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
