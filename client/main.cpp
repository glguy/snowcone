#include "app.hpp"
#include "applib.hpp"
#include "config.hpp"
#include "safecall.hpp"

#include <csignal>
#include <cstdlib>
#include <string_view>
#include <vector>

/// snowcone [ARGS]: run hub, the installed Lua program, with ARGS.
/// snowcone FILE.lua [ARGS]: run that Lua program instead.
/// Either way the program sees its own path as arg[0] and ARGS from arg[1].
/// Exits with failure if it can't load or any Lua error was reported.
auto main(int argc, char const* argv[]) -> int
{
    // A write to a pipe or socket whose reader is gone reports EPIPE instead
    // of killing the client. Child processes get the default back (process.cpp).
    std::signal(SIGPIPE, SIG_IGN);

    // argv with the program's path at index 1, where prepare_globals wants it
    auto args = std::vector<char const*>(argv, argv + argc);
    if (args.empty())
    {
        args.push_back("snowcone");
    }
    if (args.size() < 2 or not std::string_view{args[1]}.ends_with(".lua"))
    {
        args.insert(args.begin() + 1, CMAKE_INSTALL_FULL_DATAROOTDIR "/snowcone/hub/init.lua");
    }

    auto a = App{args[1]};
    auto const L = a.get_lua();

    auto loaded = false;
    try
    {
        prepare_globals(L, static_cast<int>(args.size()), args.data());
        loaded = a.reload();
        if (loaded)
        {
            a.startup();
        }
    }
    catch (std::exception const& e)
    {
        App::fatal(e.what());
    }

    // A program fails if it couldn't load or any Lua error was reported
    if (not loaded or safecall_failures() > 0)
    {
        return EXIT_FAILURE;
    }
    return EXIT_SUCCESS;
}
