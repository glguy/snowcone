#include "net/linebuffer.hpp"

#include <stdexcept>

auto LineBuffer::next_line() -> char*
{
    auto const nl = std::find(search_, end_, '\n');
    if (nl == end_) // no newline found, line incomplete
    {
        search_ = end_;
        return nullptr;
    }

    // The line ends at \n or \r\n. A NUL would cut the line short once it
    // is a C string.
    auto const stop = start_ < nl && *std::prev(nl) == '\r' ? std::prev(nl) : nl;
    if (std::find(start_, stop, '\0') != stop)
    {
        throw std::runtime_error{"NUL in a line"};
    }
    *stop = '\0';

    auto const result = start_;
    start_ = search_ = std::next(nl);

    return std::to_address(result);
}

auto LineBuffer::shift() -> void
{
    auto const first = std::begin(buffer_);
    auto const gap = std::distance(start_, first);
    if (gap != 0) // relocate incomplete line to front of buffer
    {
        end_ = std::move(start_, end_, first);
        start_ = first;
        std::advance(search_, gap);
    }
}
