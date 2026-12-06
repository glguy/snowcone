// The names keys reach Lua by (client/terminal/keys.hpp)

#include "terminal/keys.hpp"

#include <gtest/gtest.h>

#include <optional>
#include <string>

namespace {

TEST(Keys, PrintableCharactersAreThemselves)
{
    EXPECT_EQ(keys::of_code_point(U'a'), "a");
    EXPECT_EQ(keys::of_code_point(U'A'), "A");
    EXPECT_EQ(keys::of_code_point(U' '), " ");
    EXPECT_EQ(keys::of_code_point(U'~'), "~");
    EXPECT_EQ(keys::of_code_point(U' '), " ");
    EXPECT_EQ(keys::of_code_point(U'é'), "é");
    EXPECT_EQ(keys::of_code_point(U'€'), "€");
    EXPECT_EQ(keys::of_code_point(U'\U0001F600'), "\U0001F600");
}

TEST(Keys, ControlsAreNamed)
{
    EXPECT_EQ(keys::of_code_point(0x00), "C-space");
    EXPECT_EQ(keys::of_code_point(0x01), "C-a");
    EXPECT_EQ(keys::of_code_point(0x03), "C-c");
    EXPECT_EQ(keys::of_code_point(0x08), "C-h");
    EXPECT_EQ(keys::of_code_point(0x09), "tab");
    EXPECT_EQ(keys::of_code_point(0x0a), "C-j");
    EXPECT_EQ(keys::of_code_point(0x0d), "enter");
    EXPECT_EQ(keys::of_code_point(0x1a), "C-z");
    EXPECT_EQ(keys::of_code_point(0x1b), "esc");
    EXPECT_EQ(keys::of_code_point(0x1c), "C-\\");
    EXPECT_EQ(keys::of_code_point(0x1d), "C-]");
    EXPECT_EQ(keys::of_code_point(0x1e), "C-^");
    EXPECT_EQ(keys::of_code_point(0x1f), "C-_");
    EXPECT_EQ(keys::of_code_point(0x7f), "backspace");
    EXPECT_EQ(keys::of_code_point(0x80), "U+0080");
    EXPECT_EQ(keys::of_code_point(0x9f), "U+009F");
}

TEST(Keys, ExtendedKeysCarryTheirModifiers)
{
    EXPECT_EQ(keys::of_extended("kUP2"), std::optional<std::string>{"S-up"});
    EXPECT_EQ(keys::of_extended("kUP3"), std::optional<std::string>{"M-up"});
    EXPECT_EQ(keys::of_extended("kDN5"), std::optional<std::string>{"C-down"});
    EXPECT_EQ(keys::of_extended("kLFT7"), std::optional<std::string>{"M-C-left"});
    EXPECT_EQ(keys::of_extended("kRIT8"), std::optional<std::string>{"M-C-S-right"});
    EXPECT_EQ(keys::of_extended("kNXT6"), std::optional<std::string>{"C-S-pagedown"});
    EXPECT_EQ(keys::of_extended("kDC4"), std::optional<std::string>{"M-S-delete"});
    EXPECT_EQ(keys::of_extended("kUP"), std::nullopt);
    EXPECT_EQ(keys::of_extended("kUP9"), std::nullopt);
    EXPECT_EQ(keys::of_extended("kFOO5"), std::nullopt);
    EXPECT_EQ(keys::of_extended(""), std::nullopt);
}

TEST(Keys, FunctionKeysAreNamedByTheirModifiers)
{
    using opt = std::optional<std::string>;
    // xterm's kf13, kf25, kf49 and kf61: F1 with S-, C-, M- and M-S-
    EXPECT_EQ(keys::of_function_sequence("\x1b[1;2P"), opt{"S-f1"});
    EXPECT_EQ(keys::of_function_sequence("\x1b[1;5P"), opt{"C-f1"});
    EXPECT_EQ(keys::of_function_sequence("\x1b[1;3P"), opt{"M-f1"});
    EXPECT_EQ(keys::of_function_sequence("\x1b[1;4S"), opt{"M-S-f4"});
    // the older form of F1 to F4
    EXPECT_EQ(keys::of_function_sequence("\x1bO2Q"), opt{"S-f2"});
    // F5 to F12, past the gaps at 16 and 22
    EXPECT_EQ(keys::of_function_sequence("\x1b[15;5~"), opt{"C-f5"});
    EXPECT_EQ(keys::of_function_sequence("\x1b[17;2~"), opt{"S-f6"});
    EXPECT_EQ(keys::of_function_sequence("\x1b[21;8~"), opt{"M-C-S-f10"});
    EXPECT_EQ(keys::of_function_sequence("\x1b[24;6~"), opt{"C-S-f12"});

    // no modifier, or one past the parameter's range
    EXPECT_EQ(keys::of_function_sequence("\x1bOP"), std::nullopt);
    EXPECT_EQ(keys::of_function_sequence("\x1b[15~"), std::nullopt);
    EXPECT_EQ(keys::of_function_sequence("\x1b[15;1~"), std::nullopt);
    EXPECT_EQ(keys::of_function_sequence("\x1b[15;9~"), std::nullopt);
    // not a function key, or another terminal's form: rxvt's S-F1
    EXPECT_EQ(keys::of_function_sequence("\x1b[16;2~"), std::nullopt);
    EXPECT_EQ(keys::of_function_sequence("\x1b[1;2A"), std::nullopt);
    EXPECT_EQ(keys::of_function_sequence("\x1b[23$"), std::nullopt);
    EXPECT_EQ(keys::of_function_sequence("\x1b[15;5~x"), std::nullopt);
    EXPECT_EQ(keys::of_function_sequence(""), std::nullopt);
}

TEST(Keys, MetaComesFirstAndOnce)
{
    EXPECT_EQ(keys::with_meta("a"), "M-a");
    EXPECT_EQ(keys::with_meta("enter"), "M-enter");
    EXPECT_EQ(keys::with_meta("C-up"), "M-C-up");
    EXPECT_EQ(keys::with_meta("M-up"), "M-up");
}

} // namespace
