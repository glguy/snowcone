# Recognizing valid UTF-8, header-only: shared by the network code, the
# terminal output escaping and the TOML writer.
add_library(utf8 INTERFACE)
target_include_directories(utf8 INTERFACE include)
