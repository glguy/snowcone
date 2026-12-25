#include "net/linebuffer.hpp"

auto LineBuffer::next_line() -> std::optional<std::span<char>>
{
    auto const nl = std::find(search_, end_, '\n');
    if (nl == end_) // no newline found, line incomplete
    {
        search_ = end_;
        return std::nullopt;
    }

    // The line ends at \n or \r\n
    auto const stop = start_ < nl && *std::prev(nl) == '\r' ? std::prev(nl) : nl;
    *stop = '\0';

    std::span<char> const line{start_, stop};
    start_ = search_ = std::next(nl);

    return line;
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
