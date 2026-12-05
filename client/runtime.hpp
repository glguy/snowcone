#pragma once
/**
 * @file runtime.hpp
 * @brief What the Lua bindings need from the process that runs them
 *
 * The bindings start asynchronous work on an event loop and deliver its
 * results on the state's main thread. The App registers its io_context
 * here; a test can register its own without an App.
 */

#include <boost/asio/io_context.hpp>

struct lua_State;

/// Register the event loop the bindings in L start their work on. It must
/// outlive L.
auto set_io_context(lua_State* L, boost::asio::io_context& io_context) -> void;

/// The event loop registered for L, from any of its threads. Asserts that
/// one was registered.
auto get_io_context(lua_State* L) -> boost::asio::io_context&;

/// L's main thread, where callbacks run: unlike a coroutine, it is never
/// collected while the state is open
auto main_thread(lua_State* L) -> lua_State*;
