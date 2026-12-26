// The width of a character, in place of macOS's, for the static ncurses
// linked with it (CMakeLists.txt) and for ours.
//
// macOS gives no width to spacing combining marks, such as the vowel signs
// of Bengali, Hindi and Tamil that stand beside their consonant. Terminals
// give them a column, as Linux's wcwidth does, so ncurses would take a row
// of such text for shorter than it is, and its end would go onto the next.

#include <dlfcn.h>
#include <stddef.h>
#include <wchar.h>

#include "spacing_marks.h"

static int is_spacing_mark(wchar_t const c)
{
    size_t lo = 0;
    size_t hi = sizeof spacing_marks / sizeof *spacing_marks;
    while (lo < hi)
    {
        size_t const mid = lo + (hi - lo) / 2;
        if (c > spacing_marks[mid].last)
        {
            lo = mid + 1;
        }
        else if (c < spacing_marks[mid].first)
        {
            hi = mid;
        }
        else
        {
            return 1;
        }
    }
    return 0;
}

int wcwidth(wchar_t const c)
{
    static int (*system_wcwidth)(wchar_t);
    if (NULL == system_wcwidth)
    {
        system_wcwidth = (int (*)(wchar_t))dlsym(RTLD_NEXT, "wcwidth");
    }

    int const width = system_wcwidth(c);
    return 0 == width && is_spacing_mark(c) ? 1 : width;
}
