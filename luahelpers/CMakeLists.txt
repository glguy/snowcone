# Header-only helpers for writing Lua bindings in C++: the exception
# boundary, reading strings with their length, userdata and registry
# references. The client and the my* C++ libraries share them, so every
# binding follows the same conventions.
add_library(luahelpers INTERFACE)
target_include_directories(luahelpers INTERFACE include)
target_link_libraries(luahelpers INTERFACE PkgConfig::LUA)
