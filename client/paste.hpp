#pragma once
/**
 * @file paste.hpp
 * @brief Collecting a bracketed paste from the terminal's raw bytes
 */

#include <cstddef>
#include <string>
#include <string_view>

/**
 * @brief The bytes of one bracketed paste, up to its end marker.
 *
 * Bytes are added one at a time as the terminal sends them, so the marker
 * is found however it was split in transit, and pasted escape sequences
 * arrive intact. Terminals keep the marker out of pasted text. A paste past
 * max_paste is a mistake more likely than not: it is discarded, keeping
 * only a tail that may hold the start of the marker, and only its size is
 * reported.
 */
class PasteBuffer
{
    std::string text_; // the paste so far, then only a tail once discarding
    std::size_t size_ = 0; // bytes received, the end marker included
    bool discarding_ = false;

public:
    /// The most pasted text delivered
    static constexpr std::size_t max_paste = 64 * 1024;

    /// Ends a bracketed paste
    static constexpr std::string_view end_marker = "\x1b[201~";

    /// Add one byte; true once the end marker has arrived. Then text() is
    /// the paste, unless discarding().
    auto add(char const c) -> bool
    {
        text_.push_back(c);
        ++size_;
        if (text_.ends_with(end_marker))
        {
            text_.resize(text_.size() - end_marker.size());
            // The check below lets through up to a marker's length more
            discarding_ = discarding_ || text_.size() > max_paste;
            return true;
        }
        // Past the limit only a tail that may hold the start of the marker
        // is kept
        if (text_.size() > max_paste + end_marker.size())
        {
            discarding_ = true;
        }
        if (discarding_ && text_.size() >= end_marker.size())
        {
            text_.erase(0, text_.size() - (end_marker.size() - 1));
        }
        return false;
    }

    /// Whether the paste was too large to deliver
    auto discarding() const -> bool
    {
        return discarding_;
    }

    /// The bytes pasted, without the end marker, once add() returned true
    auto size() const -> std::size_t
    {
        return size_ - end_marker.size();
    }

    /// The paste, once add() returned true and not discarding()
    auto text() -> std::string&
    {
        return text_;
    }

    /// Empty, for the next paste
    auto clear() -> void
    {
        text_.clear();
        size_ = 0;
        discarding_ = false;
    }
};
