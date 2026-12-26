// WINDOW userdata: a box holding a WINDOW*, set to NULL once the window is
// deleted, with the window methods as its __index.

#define _XOPEN_SOURCE 600 // for the functions on wide characters

#include "window.h"
#include "colorpairs.h"

#include <lauxlib.h>
#include <lua.h>

#include <ncurses.h>

#include <limits.h>
#include <wchar.h>

// Registry name of the WINDOW userdata metatable
static char const window_name[] = "WINDOW*";

int checkint(lua_State* const L, int const arg)
{
    lua_Integer const i = luaL_checkinteger(L, arg);
    luaL_argcheck(L, INT_MIN <= i && i <= INT_MAX, arg, "out of range");
    return (int)i;
}

WINDOW* checkwindow(lua_State* const L, int const arg)
{
    WINDOW** const uptr = luaL_checkudata(L, arg, window_name);
    WINDOW* const win = *uptr;
    luaL_argcheck(L, NULL != win, arg, "WINDOW used after delwin");
    return win;
}

WINDOW* optwindow(lua_State* const L, int const arg)
{
    return luaL_opt(L, checkwindow, arg, stdscr);
}

// Lua: win:delwin(), also __gc and __close. Deletes the window; deleting
// again does nothing, and other uses then raise an argument error. Raises
// "delwin: ncurses error" if ncurses refuses, leaving the window live.
static int l_delwin(lua_State* const L)
{
    WINDOW** const uptr = luaL_checkudata(L, 1, window_name);

    // Allow __gc to work on a explicitly closed window
    if (NULL == *uptr)
    {
        return 0;
    }

    if (ERR == delwin(*uptr))
    {
        return luaL_error(L, "delwin: ncurses error");
    }

    *uptr = NULL;

    return 0;
}

// Whether a cell of win holds a character two cells wide, or a part of one.
// Moves the cursor.
static int is_wide(WINDOW* const win, int const y, int const x)
{
    cchar_t cell;
    wchar_t text[CCHARW_MAX + 1];
    attr_t attrs;
    short pair;
    return ERR != mvwin_wch(win, y, x, &cell)
        && ERR != getcchar(&cell, text, &attrs, &pair, NULL)
        && wcwidth(text[0]) == 2;
}

// Copies the pad to the virtual screen as pnoutrefresh does, and blanks the
// first half of a wide character whose second half is past smaxcol. ncurses
// blanks the second half of one cut on the left, but would have the terminal
// draw this one whole, over the column after or, at the screen's edge, onto
// the next row.
static int copy_pad(WINDOW* const pad, int const pminrow, int const pmincol, int const sminrow, int const smincol,
    int const smaxrow, int const smaxcol)
{
    if (ERR == pnoutrefresh(pad, pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol))
    {
        return ERR;
    }

    int const top = pminrow > 0 ? pminrow : 0; // as pnoutrefresh takes them
    int const left = pmincol > 0 ? pmincol : 0;
    int const edge = left + smaxcol - smincol;
    int rows, cols;
    getmaxyx(pad, rows, cols);
    if (edge >= cols)
    {
        return OK;
    }

    int pad_y, pad_x, screen_y, screen_x;
    getyx(pad, pad_y, pad_x);
    getyx(newscr, screen_y, screen_x);
    for (int y = top; y < rows && y - top <= smaxrow - sminrow; y++)
    {
        // Each part of a wide character reads as wide, so which one the edge
        // has is told by how many wide cells in a row end there
        int x = edge;
        while (x >= 0 && is_wide(pad, y, x))
        {
            x--;
        }
        if ((edge - x) % 2 == 1)
        {
            cchar_t cell;
            wchar_t text[CCHARW_MAX + 1];
            attr_t attrs;
            short pair;
            int color; // all of the pair's number, which can be past a short
            int const screen_row = sminrow + y - top;
            if (ERR != mvwin_wch(newscr, screen_row, smaxcol, &cell)
                && ERR != getcchar(&cell, text, &attrs, &pair, NULL))
            {
                color = pair;
#ifdef NCURSES_EXT_COLORS
                color = cell.ext_color;
#endif
                setcchar(&cell, L" ", attrs, pair, &color);
                mvwadd_wchnstr(newscr, screen_row, smaxcol, &cell, 1);
            }
        }
    }
    wmove(pad, pad_y, pad_x);
    wmove(newscr, screen_y, screen_x);
    return OK;
}

// Lua: pad:prefresh(pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol)
// Copies the pad, from (pminrow, pmincol), to that screen rectangle and
// updates the terminal; a wide character cut at either side is blank.
// Raises "prefresh: ncurses error" on failure.
static int l_prefresh(lua_State* const L)
{
    WINDOW* const win = checkwindow(L, 1);
    int const pminrow = checkint(L, 2);
    int const pmincol = checkint(L, 3);
    int const sminrow = checkint(L, 4);
    int const smincol = checkint(L, 5);
    int const smaxrow = checkint(L, 6);
    int const smaxcol = checkint(L, 7);

    if (ERR == copy_pad(win, pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol) || ERR == doupdate())
    {
        return luaL_error(L, "prefresh: ncurses error");
    }
    colorpairs_next_frame();
    return 0;
}

// Lua: pad:pnoutrefresh(pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol)
// As prefresh, but only to the virtual screen; doupdate shows it. Raises
// "pnoutrefresh: ncurses error" on failure.
static int l_pnoutrefresh(lua_State* const L)
{
    WINDOW* const win = checkwindow(L, 1);
    int const pminrow = checkint(L, 2);
    int const pmincol = checkint(L, 3);
    int const sminrow = checkint(L, 4);
    int const smincol = checkint(L, 5);
    int const smaxrow = checkint(L, 6);
    int const smaxcol = checkint(L, 7);

    if (ERR == copy_pad(win, pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol))
    {
        return luaL_error(L, "pnoutrefresh: ncurses error");
    }
    return 0;
}

// Lua: win:wresize(lines, columns). Raises "wresize: ncurses error" on
// failure.
static int l_wresize(lua_State* const L)
{
    WINDOW* const win = checkwindow(L, 1);
    int const lines = checkint(L, 2);
    int const columns = checkint(L, 3);
    if (ERR == wresize(win, lines, columns))
    {
        return luaL_error(L, "wresize: ncurses error");
    }
    return 0;
}

// Lua: win:wmove(y, x). Moves the cursor, 0-based; raises "wmove: ncurses
// error" when that is outside the window.
static int l_wmove(lua_State* const L)
{
    WINDOW* const win = checkwindow(L, 1);
    int const y = checkint(L, 2);
    int const x = checkint(L, 3);
    if (ERR == wmove(win, y, x))
    {
        return luaL_error(L, "wmove: ncurses error");
    }
    return 0;
}

// Lua: win:werase(). Blanks the window. Raises "werase: ncurses error" on
// failure.
static int l_werase(lua_State* const L)
{
    WINDOW* const win = checkwindow(L, 1);
    if (ERR == werase(win))
    {
        return luaL_error(L, "werase: ncurses error");
    }
    return 0;
}

// Lua: win:wclear(). As werase, and the terminal is cleared on the next
// refresh. Raises "wclear: ncurses error" on failure.
static int l_wclear(lua_State* const L)
{
    WINDOW* const win = checkwindow(L, 1);
    if (ERR == wclear(win))
    {
        return luaL_error(L, "wclear: ncurses error");
    }
    return 0;
}

// Lua: win:waddstr(...). Writes each string argument in turn at the cursor,
// ignoring ncurses errors, so text past the window's end is dropped.
static int l_waddstr(lua_State* const L)
{
    WINDOW* const win = checkwindow(L, 1);

    int const n = lua_gettop(L);
    for (int i = 2; i <= n; i++)
    {
        size_t len;
        char const* const str = luaL_checklstring(L, i, &len);
        (void)waddnstr(win, str, len);
        // waddnstr emits spurious errors writing to the end of a line
    }
    return 0;
}

// Metamethods of the WINDOW userdata
static luaL_Reg const MT[] = {
    {"__gc", l_delwin},
    {"__close", l_delwin},
    {0}
};

// Methods of the WINDOW userdata, its __index
static luaL_Reg const Methods[] = {
    {"delwin", l_delwin},
    {"wresize", l_wresize},
    {"wmove", l_wmove},
    {"werase", l_werase},
    {"wclear", l_wclear},
    {"prefresh", l_prefresh},
    {"pnoutrefresh", l_pnoutrefresh},
    {"waddstr", l_waddstr},
    {0}
};

// Pushes a new, empty WINDOW userdata, creating the metatable on first
// use, and returns its slot: a window stored there is owned by the
// userdata. Pushed before the window is made, so a memory error can't leak
// it; empty, it reads as deleted.
static WINDOW** pushwindow(lua_State* const L)
{
    WINDOW** const uptr = lua_newuserdatauv(L, sizeof *uptr, 0);
    *uptr = NULL;

    if (luaL_newmetatable(L, window_name))
    {
        luaL_setfuncs(L, MT, 0);
        luaL_newlibtable(L, Methods);
        luaL_setfuncs(L, Methods, 0);
        lua_setfield(L, -2, "__index");
    }
    lua_setmetatable(L, -2);
    return uptr;
}

int l_newwin(lua_State* const L)
{
    int const nlines = checkint(L, 1);
    int const ncols = checkint(L, 2);
    int const begin_y = checkint(L, 3);
    int const begin_x = checkint(L, 4);

    WINDOW** const slot = pushwindow(L);
    *slot = newwin(nlines, ncols, begin_y, begin_x);
    if (NULL == *slot)
    {
        return luaL_error(L, "newwin: ncurses error");
    }
    return 1;
}

int l_newpad(lua_State* const L)
{
    int const nlines = checkint(L, 1);
    int const ncols = checkint(L, 2);

    WINDOW** const slot = pushwindow(L);
    *slot = newpad(nlines, ncols);
    if (NULL == *slot)
    {
        return luaL_error(L, "newpad: ncurses error");
    }
    return 1;
}
