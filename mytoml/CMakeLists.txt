# The mytoml Lua library. toml11 is vendored, header-only, and private to it.
add_library(mytoml STATIC format_toml.cpp parse_toml.cpp mytoml.cpp)
target_include_directories(mytoml PUBLIC include)
target_include_directories(mytoml PRIVATE toml11)
target_link_libraries(mytoml PRIVATE utf8 PkgConfig::LUA)
