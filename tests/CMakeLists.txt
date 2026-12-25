find_package(GTest 1.11)

# Drives client/irc/session.cpp with real Lua against a local TCP server.
# The real OpenSSL Lua bindings are linked; the ncurses-dependent pieces are
# replaced by stubs in the test itself.
add_executable(tests-session tests-session.cpp)
target_link_libraries(tests-session PRIVATE snowcone_bindings)
add_test(NAME tests-session COMMAND tests-session)

if(GTest_FOUND)
add_executable(tests-ircmsg tests-ircmsg.cpp)
target_link_libraries(tests-ircmsg PRIVATE ircmsg GTest::gtest_main)
gtest_discover_tests(tests-ircmsg)

add_executable(tests-base64 tests-base64.cpp)
target_link_libraries(tests-base64 PRIVATE mybase64 GTest::gmock GTest::gtest_main)
gtest_discover_tests(tests-base64)

add_executable(tests-escape tests-escape.cpp)
target_link_libraries(tests-escape PRIVATE snowcone_bindings GTest::gtest_main)
gtest_discover_tests(tests-escape)

add_executable(tests-paste tests-paste.cpp)
target_link_libraries(tests-paste PRIVATE snowcone_terminal GTest::gtest_main)
gtest_discover_tests(tests-paste)

add_executable(tests-keys tests-keys.cpp)
target_link_libraries(tests-keys PRIVATE snowcone_terminal GTest::gtest_main)
gtest_discover_tests(tests-keys)

add_executable(tests-connection tests-connection.cpp)
target_link_libraries(tests-connection PRIVATE snowcone_net GTest::gtest_main)
gtest_discover_tests(tests-connection)

# SCTP over the Linux kernel; a kernel without it skips what needs it
if(SNOWCONE_HAVE_KERNEL_SCTP)
add_executable(tests-sctp tests-sctp.cpp)
target_link_libraries(tests-sctp PRIVATE snowcone_net GTest::gtest_main)
gtest_discover_tests(tests-sctp)
endif()

add_executable(tests-http-server tests-http-server.cpp)
target_link_libraries(tests-http-server PRIVATE snowcone_net GTest::gtest_main)
gtest_discover_tests(tests-http-server)

# Runs the client on a pseudo-terminal with the scripts in terminal/, and
# keeps the screen with libvterm
pkg_check_modules(VTERM IMPORTED_TARGET vterm)
if(VTERM_FOUND)
  add_executable(tests-terminal tests-terminal.cpp)
  target_compile_definitions(tests-terminal PRIVATE
    SNOWCONE_PATH="$<TARGET_FILE:snowcone>"
    SOURCE_DIR="${PROJECT_SOURCE_DIR}"
    TERMINAL_SCRIPTS="${CMAKE_CURRENT_SOURCE_DIR}/terminal")
  target_link_libraries(tests-terminal PRIVATE PkgConfig::VTERM GTest::gtest_main)
  if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    target_link_libraries(tests-terminal PRIVATE util) # forkpty before glibc 2.34
  endif()
  add_dependencies(tests-terminal snowcone)
  gtest_discover_tests(tests-terminal)
else()
  message(STATUS "libvterm not found; skipping tests-terminal")
endif()

else()
  message(WARNING "GoogleTest not found; skipping the C++ tests but tests-session")
endif()

# Lua tests run inside the real client, without a UI: snowcone exits once
# the test has no work left, and nonzero after any uncaught Lua error.
set(lua_tests test-dnslookup test-escape test-execute test-execute-dns test-files test-print test-sasl test-scram test-search-path test-strings)
# mygeoip is only built with libGeoIP
if(GEOIP_FOUND)
  list(APPEND lua_tests test-geoip)
else()
  message(STATUS "libGeoIP not found; skipping test-geoip")
endif()
foreach(name ${lua_tests})
  add_test(NAME ${name}
    COMMAND snowcone "${CMAKE_CURRENT_SOURCE_DIR}/${name}.lua")
  set_tests_properties(${name} PROPERTIES TIMEOUT 30)
endforeach()

# hub's tests share tests/hub/lib.lua and load hub from the source tree;
# every hub/test-*.lua is one, found again when one is added
file(GLOB hub_tests CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/hub/test-*.lua")
foreach(file ${hub_tests})
  get_filename_component(name "${file}" NAME_WE)
  add_test(NAME hub-${name}
    COMMAND snowcone "${CMAKE_CURRENT_SOURCE_DIR}/hub/${name}.lua")
  set_tests_properties(hub-${name} PROPERTIES TIMEOUT 30)
endforeach()
# the GitHub plugin needs luajson or dkjson, and skips without either
set_tests_properties(hub-test-github PROPERTIES SKIP_RETURN_CODE 77)
# spell checking needs snowcone built with hunspell, and skips without it
set_tests_properties(hub-test-spell PROPERTIES SKIP_RETURN_CODE 77)
# watches fall back to Lua patterns without rex_pcre2
add_test(NAME hub-test-snotice-no-pcre2
  COMMAND snowcone "${CMAKE_CURRENT_SOURCE_DIR}/hub/test-snotice.lua")
set_tests_properties(hub-test-snotice-no-pcre2 PROPERTIES TIMEOUT 30
  ENVIRONMENT HUB_TEST_HIDE=rex_pcre2)
# prefilter regexes are refused without rex_pcre2
add_test(NAME hub-test-lib-no-pcre2
  COMMAND snowcone "${CMAKE_CURRENT_SOURCE_DIR}/hub/test-lib.lua")
set_tests_properties(hub-test-lib-no-pcre2 PROPERTIES TIMEOUT 30
  ENVIRONMENT HUB_TEST_HIDE=rex_pcre2)
# mention regexes fail the load without rex_pcre2
add_test(NAME hub-test-config-no-pcre2
  COMMAND snowcone "${CMAKE_CURRENT_SOURCE_DIR}/hub/test-config.lua")
set_tests_properties(hub-test-config-no-pcre2 PROPERTIES TIMEOUT 30
  ENVIRONMENT HUB_TEST_HIDE=rex_pcre2)
# the detail and buffer filters fall back to Lua patterns without rex_pcre2
add_test(NAME hub-test-details-no-pcre2
  COMMAND snowcone "${CMAKE_CURRENT_SOURCE_DIR}/hub/test-details.lua")
set_tests_properties(hub-test-details-no-pcre2 PROPERTIES TIMEOUT 30
  ENVIRONMENT HUB_TEST_HIDE=rex_pcre2)

add_test(NAME script-execute
  COMMAND sh -c "exec \"$0\" \"$1\" </dev/null" $<TARGET_FILE:snowcone> "${CMAKE_CURRENT_SOURCE_DIR}/script-execute.lua")
set_tests_properties(script-execute PROPERTIES TIMEOUT 30)

# On a UTF-8 locale whose decimal point is a comma, where there is one
add_test(NAME script-ui
  COMMAND sh -c ": | exec \"$0\" \"$1\" >/dev/null" $<TARGET_FILE:snowcone> "${CMAKE_CURRENT_SOURCE_DIR}/script-ui.lua")
set_tests_properties(script-ui PROPERTIES TIMEOUT 30
  ENVIRONMENT "TERM=xterm-256color;LC_ALL=de_DE.UTF-8")

# Drives start_httpd with curl through snowcone.execute
find_program(CURL curl)
if(CURL)
  add_test(NAME script-httpd
    COMMAND snowcone "${CMAKE_CURRENT_SOURCE_DIR}/script-httpd.lua")
  # A failed check can leave a listener open, so the timeout ends the run
  set_tests_properties(script-httpd PROPERTIES TIMEOUT 60)
else()
  message(STATUS "curl not found; skipping script-httpd")
endif()

find_program(LUACHECK luacheck)
if(LUACHECK)
add_test(NAME luacheck-hub
  WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/hub"
  COMMAND ${LUACHECK} ".")
add_test(NAME luacheck-plugins
  WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/plugins"
  COMMAND ${LUACHECK} ".")
add_test(NAME luacheck-tests
  WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/tests"
  COMMAND ${LUACHECK} ".")
add_test(NAME luacheck-docs
  WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/docs/gen"
  COMMAND ${LUACHECK} ".")
else()
  message(STATUS "luacheck not found; skipping luacheck-*")
endif()
