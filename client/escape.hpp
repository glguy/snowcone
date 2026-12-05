#pragma once
/**
 * @file escape.hpp
 * @brief Writing untrusted text to the terminal
 */

#include "net/utf8.hpp"

#include <cstddef>
#include <cstdio>
#include <string_view>

/**
 * @brief Write text that may hold untrusted data (an error message quoting
 * a server's line, say) to a terminal, so it can't send control sequences.
 * Newlines and tabs pass, as do printable ASCII and valid UTF-8 other than
 * the C1 controls (U+0080 to U+009F, which some terminals obey). Overlong
 * forms, surrogates and code points past U+10FFFF aren't valid, so a
 * lenient decoder can't read one as a control. Any other byte is written
 * as \xNN. Nothing is allocated, so the panic handler can
 * use it.
 */
inline auto write_escaped(std::FILE* const out, std::string_view const str) -> void
{
    for (std::size_t i = 0; i < str.size();)
    {
        auto const c = static_cast<unsigned char>(str[i]);
        std::size_t len = 0; // of a sequence to copy, or 0 to escape c
        if (c == '\n' || c == '\t' || (0x20 <= c && c < 0x7f))
        {
            len = 1;
        }
        else if (c >= 0x80)
        {
            len = utf8_sequence_length(str.substr(i));
            // the C1 controls are U+0080 to U+009F: C2 80 to C2 9F
            if (len == 2 && c == 0xc2 && static_cast<unsigned char>(str[i + 1]) < 0xa0)
            {
                len = 0;
            }
        }

        if (len > 0)
        {
            std::fwrite(str.data() + i, 1, len, out);
            i += len;
        }
        else
        {
            std::fprintf(out, "\\x%02x", c);
            ++i;
        }
    }
}
