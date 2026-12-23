#pragma once
/**
 * @file completion.hpp
 * @brief What the App's and the terminal's coroutines do as they end
 */

#include <boost/asio/error.hpp>
#include <boost/system/error_code.hpp>

#include <exception>

/// Completion handler for top-level coroutines: an exception that escapes
/// one is a bug, so let it propagate out of io_context.run().
inline auto rethrow(std::exception_ptr const e) -> void
{
    if (e)
    {
        std::rethrow_exception(e);
    }
}

/// Errors that just mean an I/O object was canceled or closed on purpose.
inline auto is_stop(boost::system::error_code const& ec) -> bool
{
    return ec == boost::asio::error::operation_aborted
        || ec == boost::asio::error::bad_descriptor;
}
